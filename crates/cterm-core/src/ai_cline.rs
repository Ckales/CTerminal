//! IPC with the bundled Cline SDK. Tool proposals are validated as in the native transport.

use std::process::Stdio;

use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

use super::*;

const WORKER_INPUT_TIMEOUT: Duration = Duration::from_secs(60);
const ACTIVITY_LINE: &[u8] = b"{\"kind\":\"activity\"}\n";
const REPAIR_CONFIRMATION_MARKER: &str = "[[CTERMINAL_AWAITING_REPAIR_CONFIRMATION]]";

fn repair_follow_up_prompt() -> String {
    format!(
        "\n\n修复进度：定位原因后，按用户任务决定下一步。用户已要求修复时，继续推进授权范围内的修复并验证。\
         需要批准某条终端命令时，使用现有工具确认流程。\
         如果修复仍有待办，而且必须先请用户决定是否继续或确认修复方向，回复第一行写 {REPAIR_CONFIRMATION_MARKER}，\
         后接空格和一行 JSON 数组，再换行写正文。数组元素格式为 {{\"label\":\"按钮标题\",\"draft\":\"用户可发送的后续消息\"}}。\
         按推荐顺序列出当前问题真正可选的下一步。标题用具体动词和对象，后续消息用用户口吻写清操作对象、改动范围和可行的验证方式。\
         根据本轮事实生成标题和消息，语言跟随用户。只写有实际区别的选项，避免泛泛的「继续修复」、臆测和未经用户同意的授权。\
         正文写明已完成的排查、尚未完成的修复和需要用户做出的决定。\
         仅要求诊断且无需确认后续修复、修复已完成、尚缺现场信息或具体命令已提交确认时，省略此标记。\
         清楚写明实际做了哪些修改和验证。"
    )
}

fn repair_suggestions(header: &str) -> Option<Vec<RepairSuggestion>> {
    let payload = header.strip_prefix(REPAIR_CONFIRMATION_MARKER)?.trim();
    let options = serde_json::from_str::<Vec<Value>>(payload).unwrap_or_default();
    Some(
        options
            .into_iter()
            .filter_map(|option| serde_json::from_value::<RepairSuggestion>(option).ok())
            .filter(|option| !option.label.trim().is_empty() && !option.draft.trim().is_empty())
            .collect(),
    )
}

#[path = "cline_runtime.rs"]
mod runtime;

pub(super) async fn stream<F>(
    url: &str,
    api_key: &str,
    body: &str,
    cancelled: Arc<AtomicBool>,
    tools_enabled: bool,
    purpose: ClinePurpose,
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
    let mut request: Value = serde_json::from_str(body).map_err(|_| tr("无法构造 AI 请求"))?;
    let follow_up = matches!(purpose, ClinePurpose::Conversation);
    if follow_up {
        let system = &mut request["messages"][0]["content"];
        let prompt = system.as_str().ok_or_else(|| tr("无法构造 AI 请求"))?;
        *system = Value::String(format!("{prompt}{}", repair_follow_up_prompt()));
    }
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
        follow_up,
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
    follow_up: bool,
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
    let mut first_line = follow_up.then(String::new);
    let mut awaiting_repair = None;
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
        let kind = event["kind"].as_str();
        if matches!(kind, Some("tool" | "done")) {
            if let Some(header) = first_line.take() {
                if !header.is_empty()
                    && !header.starts_with(REPAIR_CONFIRMATION_MARKER)
                    && !on_event(ChatEvent::Delta(header))
                {
                    return Ok(ChatStreamOutcome::Cancelled);
                }
            }
        }
        match kind {
            Some("delta") => {
                let text = event["text"]
                    .as_str()
                    .ok_or_else(|| tr("AI 流式响应格式无法识别"))?;
                let text = if let Some(header) = first_line.as_mut() {
                    let newline = text.find('\n').map(|offset| header.len() + offset);
                    header.push_str(text);
                    if let Some(newline) = newline {
                        awaiting_repair = repair_suggestions(&header[..newline]);
                        if awaiting_repair.is_some() {
                            header.drain(..=newline);
                        }
                    } else if REPAIR_CONFIRMATION_MARKER.starts_with(header.as_str())
                        || header.starts_with(REPAIR_CONFIRMATION_MARKER)
                    {
                        // Hold the metadata line through any split model deltas.
                        continue;
                    }
                    first_line.take().unwrap()
                } else {
                    text.to_owned()
                };
                if !text.is_empty() && !on_event(ChatEvent::Delta(text)) {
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
            Some("done") => {
                return Ok(awaiting_repair.map_or(
                    ChatStreamOutcome::Completed,
                    ChatStreamOutcome::AwaitingRepairConfirmation,
                ));
            }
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
    async fn a_split_repair_marker_is_only_used_on_completed_conversations() {
        let marker = REPAIR_CONFIRMATION_MARKER;
        let suggestions = vec![
            RepairSuggestion {
                label: "Correct the config reference".into(),
                draft: "Correct the broken service config reference and validate the config."
                    .into(),
            },
            RepairSuggestion {
                label: "Preview the rollback".into(),
                draft: "Show the difference from the previous config before reverting it.".into(),
            },
        ];
        let payload = serde_json::to_string(&suggestions).unwrap();
        let model_output = [
            json!({"kind": "delta", "text": &marker[..12]}),
            json!({"kind": "delta", "text": format!("{} {}", &marker[12..], &payload[..12])}),
            json!({"kind": "delta", "text": format!("{}\r", &payload[12..])}),
            json!({"kind": "delta", "text": "\nThe repair is pending."}),
        ];
        for (follow_up, ending, expected_outcome, expected_text) in [
            (
                true,
                "done",
                Ok(ChatStreamOutcome::AwaitingRepairConfirmation(suggestions)),
                "The repair is pending.".into(),
            ),
            (
                false,
                "done",
                Ok(ChatStreamOutcome::Completed),
                format!("{marker} {payload}\r\nThe repair is pending."),
            ),
            (
                true,
                "error",
                Err(tr("Cline SDK 请求失败，请查看日志")),
                "The repair is pending.".into(),
            ),
        ] {
            let frames = model_output
                .iter()
                .chain(&[json!({"kind": ending})])
                .map(|frame| format!("{frame}\n"))
                .collect::<String>();
            let mut text = String::new();
            let outcome = read_events(
                frames.as_bytes(),
                "unit-test-key",
                Arc::new(AtomicBool::new(false)),
                false,
                follow_up,
                Duration::from_secs(1),
                &mut |event| {
                    if let ChatEvent::Delta(delta) = event {
                        text.push_str(&delta);
                    }
                    true
                },
            )
            .await;
            assert_eq!(outcome, expected_outcome);
            assert_eq!(text, expected_text);
        }
    }

    #[test]
    fn invalid_suggestions_do_not_replace_valid_model_options() {
        let marker = REPAIR_CONFIRMATION_MARKER;
        let payload = json!([
            {"label": "empty", "draft": " "},
            {"label": 1, "draft": "wrong type"},
            {"label": "Check configuration", "draft": "Check the current configuration for missing references."}
        ]);
        assert_eq!(
            repair_suggestions(&format!("{marker} {payload}")),
            Some(vec![RepairSuggestion {
                label: "Check configuration".into(),
                draft: "Check the current configuration for missing references.".into(),
            }])
        );
        assert_eq!(repair_suggestions(marker), Some(vec![]));
        assert_eq!(repair_suggestions(&format!("{marker} {{")), Some(vec![]));
        assert_eq!(repair_suggestions("Ordinary response"), None);
    }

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
            false,
            Duration::from_millis(20),
            &mut |_| panic!("activity is not a visible chat event"),
        )
        .await;
        assert_eq!(result, Err(tr("AI 流式响应读取超时")));
    }
}
