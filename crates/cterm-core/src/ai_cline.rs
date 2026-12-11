//! IPC with the bundled Cline SDK. Tool proposals are validated as in the native transport.

use std::process::Stdio;

use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

use super::*;

const WORKER_INPUT_TIMEOUT: Duration = Duration::from_secs(60);
const ACTIVITY_LINE: &[u8] = b"{\"kind\":\"activity\"}\n";
const REPAIR_CONFIRMATION_MARKER: &str = "[[CTERMINAL_AWAITING_REPAIR_CONFIRMATION]]";

/// 追加到系统提示：多步骤任务不中途停下，未完成时总是给出下一步建议。
fn follow_up_prompt(tools_enabled: bool) -> String {
    let mut prompt = String::from("\n\n任务推进：");
    if tools_enabled {
        prompt.push_str(concat!(
            "用户的目标需要多个步骤时，完成一步就直接进行下一步，直到目标完成，",
            "不要在步骤之间停下来汇报并等待用户说「继续」。完成下一步需要命令或终端内容时直接调用工具，",
            "需要批准的命令由确认卡片交给用户批准，不要先用文字询问是否继续或是否需要你来处理。只在下列情况结束回复：",
            "用户的目标已全部完成并验证；下一步只能由用户完成，例如在浏览器或本地编辑器中操作、提供只有用户知道的信息；",
            "做法存在需要用户选择的差异；工具被拒绝、失败或缺少权限而无法继续。\n"
        ));
    }
    prompt.push_str(&format!(
        "下一步建议：结束回复前，判断用户的目标是否还有未完成的部分。只要还有，回复第一行必须单独写 {REPAIR_CONFIRMATION_MARKER}，\
         后接一个空格和一行 JSON 数组，再换行写正文；目标已全部完成并验证时不写这一行。\
         数组按推荐顺序列出 1 到 3 条用户可以直接发送的后续消息，格式为 {{\"label\":\"简短标题\",\"draft\":\"后续消息\"}}。\
         第一条写按当前结论用户最应该发送的那条：由你继续处理时，写明要你做的操作和范围；\
         需要用户提供信息或亲自操作时，写明提供或操作的内容，使你收到后能直接继续，不要只写「继续」。\
         其余条目只在做法有实际区别时列出。语言跟随用户。\
         正文写明已完成的内容、尚未完成的部分和下一步，区分已验证的事实与推测。"
    ));
    prompt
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
        *system = Value::String(format!("{prompt}{}", follow_up_prompt(tools_enabled)));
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

    #[test]
    fn follow_up_prompt_always_asks_for_next_steps_and_autonomy_only_with_tools() {
        for tools_enabled in [true, false] {
            let prompt = follow_up_prompt(tools_enabled);
            assert!(prompt.contains(REPAIR_CONFIRMATION_MARKER));
            assert!(prompt.contains("只要还有，回复第一行必须单独写"));
            assert!(prompt.contains("目标已全部完成并验证时不写这一行"));
            assert_eq!(
                prompt.contains("直到目标完成，不要在步骤之间停下来"),
                tools_enabled,
            );
        }
    }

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
