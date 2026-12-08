//! IPC with the bundled Cline SDK. Tool proposals are validated as in the native transport.

use std::process::Stdio;

use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

use super::*;

const WORKER_INPUT_TIMEOUT: Duration = Duration::from_secs(60);
const ACTIVITY_LINE: &[u8] = b"{\"kind\":\"activity\"}\n";

#[path = "cline_runtime.rs"]
mod runtime;

pub(super) async fn stream<F>(
    url: &str,
    api_key: &str,
    body: &str,
    cancelled: Arc<AtomicBool>,
    tools_enabled: bool,
    idle_timeout: Duration,
    on_event: &mut F,
) -> Result<ChatStreamOutcome, String>
where
    F: FnMut(ChatEvent) -> bool,
{
    let directory = tokio::select! {
        biased;
        _ = wait_for_cancel(cancelled.clone()) => return Ok(ChatStreamOutcome::Cancelled),
        result = runtime::ensure_runtime(|status| {
            if !on_event(ChatEvent::Status(tr(status))) {
                cancelled.store(true, Ordering::Release);
            }
        }) => result?,
    };
    let node = directory.join(runtime::node_name());
    let worker = directory.join("worker.mjs");
    if !node.is_file() || !worker.is_file() {
        return Err(tr("找不到 Cline SDK 运行环境"));
    }
    let request: Value = serde_json::from_str(body).map_err(|_| tr("无法构造 AI 请求"))?;
    let input = json!({ "url": url, "apiKey": api_key, "request": request }).to_string();
    let mut command = runtime::background_command(node);
    command
        .arg(worker)
        .current_dir(&directory)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped());
    let mut child = command.spawn().map_err(|_| tr("无法启动 Cline SDK"))?;
    let mut stdin = child.stdin.take().ok_or_else(|| tr("无法启动 Cline SDK"))?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| tr("无法启动 Cline SDK"))?;

    tokio::select! {
        biased;
        _ = wait_for_cancel(cancelled.clone()) => return Ok(ChatStreamOutcome::Cancelled),
        result = tokio::time::timeout(WORKER_INPUT_TIMEOUT, stdin.write_all(input.as_bytes())) => {
            result.ok().and_then(Result::ok)
                .ok_or_else(|| tr("Cline SDK 请求失败，请查看日志"))?;
        }
    }
    drop(stdin);

    read_events(
        BufReader::new(stdout),
        api_key,
        cancelled,
        tools_enabled,
        idle_timeout,
        on_event,
    )
    .await
}

async fn read_events<R, F>(
    mut reader: R,
    api_key: &str,
    cancelled: Arc<AtomicBool>,
    tools_enabled: bool,
    idle_timeout: Duration,
    on_event: &mut F,
) -> Result<ChatStreamOutcome, String>
where
    R: tokio::io::AsyncBufRead + Unpin,
    F: FnMut(ChatEvent) -> bool,
{
    let mut buffer = Vec::new();
    let mut response_bytes = 0;
    let mut last_status = None;
    loop {
        buffer.clear();
        let max_event_bytes = (MAX_SSE_BYTES - response_bytes + 1).max(ACTIVITY_LINE.len()) as u64;
        let mut limited = (&mut reader).take(max_event_bytes);
        let size = tokio::select! {
            biased;
            _ = wait_for_cancel(cancelled.clone()) => return Ok(ChatStreamOutcome::Cancelled),
            result = tokio::time::timeout(idle_timeout, limited.read_until(b'\n', &mut buffer)) => {
                result.map_err(|_| tr("AI 流式响应读取超时"))?
                    .map_err(|_| tr("AI 请求读取失败"))?
            }
        };
        if size == 0 {
            return Err(tr("AI 流式响应已截断"));
        }
        if buffer == ACTIVITY_LINE {
            continue;
        }
        response_bytes += size;
        if response_bytes > MAX_SSE_BYTES {
            return Err(tr("AI 响应超过大小限制"));
        }
        let event: Value =
            serde_json::from_slice(&buffer).map_err(|_| tr("AI 流式响应格式无法识别"))?;
        match event["kind"].as_str() {
            Some("delta") => {
                let text = event["text"]
                    .as_str()
                    .ok_or_else(|| tr("AI 流式响应格式无法识别"))?;
                if !on_event(ChatEvent::Delta(text.to_owned())) {
                    return Ok(ChatStreamOutcome::Cancelled);
                }
            }
            Some("tool") => {
                let call = ToolCallFragments {
                    id: event["id"].as_str().unwrap_or_default().to_owned(),
                    name: event["name"].as_str().unwrap_or_default().to_owned(),
                    arguments: event["arguments"].as_str().unwrap_or_default().to_owned(),
                };
                return finish_stream(
                    Some("tool_calls"),
                    HashMap::from([(0, call)]),
                    tools_enabled,
                    cancelled,
                    on_event,
                );
            }
            Some("done") => return Ok(ChatStreamOutcome::Completed),
            Some("invalid_tool") => return Err(tr("AI 工具调用格式无效")),
            Some("context_overflow") => {
                return Err(tr("AI 请求超过模型上下文限制，请缩短当前消息或减少附件"));
            }
            Some("http_error") => {
                let Some(status) = event["status"].as_u64().and_then(|v| u16::try_from(v).ok())
                else {
                    continue;
                };
                let mut headers = reqwest::header::HeaderMap::new();
                if let Some(id) = event["requestId"]
                    .as_str()
                    .and_then(|value| value.parse().ok())
                {
                    headers.insert("x-request-id", id);
                }
                let fields = json!({ "error": { "type": event["type"], "code": event["code"], "param": event["param"] } }).to_string();
                let entry =
                    http_error_diagnostics("cline", status, &headers, fields.as_bytes(), api_key);
                crate::log::warn(&entry);
                last_status = Some(status);
            }
            Some("retry_responses") => {
                crate::log::info("AI SDK compatibility retry protocol=responses");
                last_status = None;
            }
            Some("error") => {
                return Err(match last_status {
                    Some(status) => trf!("AI 服务返回 HTTP {status}", status = status),
                    None => tr("Cline SDK 请求失败，请查看日志"),
                });
            }
            _ => return Err(tr("AI 流式响应格式无法识别")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn upstream_activity_keeps_the_stream_alive_without_visible_text() {
        let idle_timeout = Duration::from_millis(300);
        let (mut worker, host) = tokio::io::duplex(1024);
        let producer = async {
            for _ in 0..4 {
                tokio::time::sleep(Duration::from_millis(100)).await;
                worker.write_all(ACTIVITY_LINE).await.unwrap();
            }
            worker
                .write_all(b"{\"kind\":\"delta\",\"text\":\"response\"}\n{\"kind\":\"done\"}\n")
                .await
                .unwrap();
        };
        let mut events = Vec::new();
        let mut collect = |event| {
            events.push(event);
            true
        };
        let (outcome, _) = tokio::join!(
            read_events(
                BufReader::new(host),
                "unit-test-key",
                Arc::new(AtomicBool::new(false)),
                false,
                idle_timeout,
                &mut collect,
            ),
            producer,
        );
        assert_eq!(outcome, Ok(ChatStreamOutcome::Completed));
        assert_eq!(events, [ChatEvent::Delta("response".into())]);
    }

    #[tokio::test]
    async fn stalled_worker_reports_read_timeout() {
        let (mut worker, host) = tokio::io::duplex(1024);
        worker.write_all(ACTIVITY_LINE).await.unwrap();
        let result = read_events(
            BufReader::new(host),
            "unit-test-key",
            Arc::new(AtomicBool::new(false)),
            false,
            Duration::from_millis(20),
            &mut |_| panic!("activity is not a visible chat event"),
        )
        .await;
        assert_eq!(result, Err(tr("AI 流式响应读取超时")));
    }
}
