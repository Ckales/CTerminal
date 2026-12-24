//! AI 请求的 FRB 薄桥接；配置和聊天逻辑由 cterm-core 负责。

use crate::frb_generated::StreamSink;
use flutter_rust_bridge::frb;

pub struct AiChatEvent {
    pub kind: String,
    pub text: String,
}

fn chat_completion(outcome: cterm_core::ai::ChatStreamOutcome) -> AiChatEvent {
    use cterm_core::ai::ChatStreamOutcome;

    let (kind, text) = match outcome {
        ChatStreamOutcome::Completed => ("done", String::new()),
        ChatStreamOutcome::AwaitingRepairConfirmation(suggestions) => (
            "repair_confirmation",
            serde_json::to_string(&suggestions).expect("repair suggestions always serialize"),
        ),
        ChatStreamOutcome::Cancelled => ("cancelled", String::new()),
    };
    AiChatEvent {
        kind: kind.into(),
        text,
    }
}

#[frb(sync)]
pub fn ai_presets_defaults() -> String {
    serde_json::to_string(&cterm_core::config::default_ai_prompt_presets())
        .expect("default AI presets always serialize")
}

#[frb(sync)]
pub fn ai_chat_prepare() -> u32 {
    cterm_core::ai::prepare_chat()
}

#[frb(sync)]
pub fn ai_chat_cancel(request_id: u32) {
    cterm_core::ai::cancel_chat(request_id);
}

pub async fn ai_chat_stream(
    request_id: u32,
    preset_id: String,
    messages_json: String,
    context: String,
    sink: StreamSink<AiChatEvent>,
) -> Result<(), String> {
    let config = match cterm_core::config::load() {
        Ok(config) => config,
        Err(error) => {
            cterm_core::ai::discard_chat(request_id);
            let _ = sink.add(AiChatEvent {
                kind: "error".into(),
                text: error.clone(),
            });
            return Err(error);
        }
    };
    let result = cterm_core::ai::stream_cline(
        request_id,
        &config.ai,
        &preset_id,
        &messages_json,
        &context,
        false,
        None,
        cterm_core::ai::ClinePurpose::Conversation,
        |event| match event {
            cterm_core::ai::ChatEvent::Delta(text) => sink
                .add(AiChatEvent {
                    kind: "delta".into(),
                    text,
                })
                .is_ok(),
            cterm_core::ai::ChatEvent::Status(text) => sink
                .add(AiChatEvent {
                    kind: "status".into(),
                    text,
                })
                .is_ok(),
            cterm_core::ai::ChatEvent::ToolCalls(_) => false,
        },
    )
    .await;
    match result {
        Ok(outcome) => {
            let _ = sink.add(chat_completion(outcome));
            Ok(())
        }
        Err(error) => {
            let _ = sink.add(AiChatEvent {
                kind: "error".into(),
                text: error.clone(),
            });
            Err(error)
        }
    }
}

pub async fn ai_conversation_digest(
    request_id: u32,
    purpose: String,
    messages_json: String,
) -> Result<String, String> {
    let config = match cterm_core::config::load() {
        Ok(config) => config,
        Err(error) => {
            cterm_core::ai::discard_chat(request_id);
            return Err(error);
        }
    };
    let result =
        cterm_core::ai_digest::summarize(request_id, &config.ai, &purpose, &messages_json).await;
    if result.is_err() {
        cterm_core::ai::discard_chat(request_id);
    }
    result
}

#[frb(sync)]
pub fn ai_memory_scope(
    profile_type: String,
    profile_id: String,
    profile_name: String,
    cwd: String,
) -> String {
    serde_json::to_string(&cterm_core::ai_memory::scope(
        &profile_type,
        &profile_id,
        &profile_name,
        &cwd,
    ))
    .expect("AI memory scope always serializes")
}

#[frb(sync)]
pub fn ai_memory_group_scope(scopes_json: String) -> Result<String, String> {
    let scopes = serde_json::from_str(&scopes_json)
        .map_err(|error| format!("AI memory scopes JSON is invalid: {error}"))?;
    let scope = cterm_core::ai_memory::group_scope(scopes);
    serde_json::to_string(&scope).map_err(|error| error.to_string())
}

#[frb(sync)]
pub fn ai_memory_load() -> Result<String, String> {
    cterm_core::ai_memory::load()
}

#[frb(sync)]
pub fn ai_memory_context(scope_json: String) -> Result<String, String> {
    let scope = serde_json::from_str(&scope_json)
        .map_err(|error| format!("AI memory scope JSON is invalid: {error}"))?;
    cterm_core::ai_memory::context(&scope)
}

pub async fn ai_memory_append(
    scope_json: String,
    notes_json: String,
    generation: u64,
) -> Result<(), String> {
    let scope = serde_json::from_str(&scope_json)
        .map_err(|error| format!("AI memory scope JSON is invalid: {error}"))?;
    let notes = serde_json::from_str(&notes_json)
        .map_err(|error| format!("AI memory notes JSON is invalid: {error}"))?;
    cterm_core::ai_memory::append(scope, notes, generation)
}

pub async fn ai_memory_delete(id: String) -> Result<(), String> {
    cterm_core::ai_memory::delete(&id)
}

#[frb(sync)]
pub fn ai_status() -> bool {
    cterm_core::ai::has_api_key()
}

pub fn ai_set_api_key(value: String) -> Result<(), String> {
    cterm_core::ai::set_api_key(&value)
}

pub fn ai_chat(messages_json: String, context: String) -> Result<String, String> {
    let config = cterm_core::config::load()?;
    cterm_core::ai::chat(&config.ai, &messages_json, &context)
}

/// 工具模式以发起请求的终端作为对话锚点；可选目标列表限定命令提案范围。
pub async fn ai_agent_stream(
    request_id: u32,
    preset_id: String,
    messages_json: String,
    context: String,
    terminal_id: u32,
    targets_json: Option<String>,
    sink: StreamSink<AiChatEvent>,
) -> Result<(), String> {
    let config = match cterm_core::config::load() {
        Ok(config) => config,
        Err(error) => {
            cterm_core::ai::discard_chat(request_id);
            return Err(error);
        }
    };
    let explicit_targets = match targets_json
        .as_deref()
        .map(cterm_core::ai::parse_terminal_targets)
        .transpose()
    {
        Ok(targets) => targets,
        Err(error) => {
            cterm_core::ai::discard_chat(request_id);
            return Err(error);
        }
    };
    let has_terminal = match &explicit_targets {
        Some(targets) => targets
            .iter()
            .all(|target| crate::api::terminal::session_by_id(target.id).is_some()),
        None => crate::api::terminal::session_by_id(terminal_id).is_some(),
    };
    if !has_terminal {
        cterm_core::ai::discard_chat(request_id);
        return Err(cterm_core::i18n::tr(
            "所选目标终端已关闭或不存在，请重新选择",
        ));
    }
    let normalized_targets = explicit_targets
        .as_ref()
        .map(serde_json::to_string)
        .transpose()
        .map_err(|_| cterm_core::i18n::tr("目标终端列表无效"))?;
    let result = cterm_core::ai::stream_cline(
        request_id,
        &config.ai,
        &preset_id,
        &messages_json,
        &context,
        true,
        normalized_targets.as_deref(),
        cterm_core::ai::ClinePurpose::Conversation,
        |event| {
            let (kind, text) = match event {
                cterm_core::ai::ChatEvent::Status(text) => ("status", text),
                cterm_core::ai::ChatEvent::Delta(text) => ("delta", text),
                cterm_core::ai::ChatEvent::ToolCalls(text) => ("tool_calls", text),
            };
            sink.add(AiChatEvent {
                kind: kind.into(),
                text,
            })
            .is_ok()
        },
    )
    .await;
    match result {
        Ok(outcome) => {
            let _ = sink.add(chat_completion(outcome));
            Ok(())
        }
        Err(error) => {
            let _ = sink.add(AiChatEvent {
                kind: "error".into(),
                text: error.clone(),
            });
            Err(error)
        }
    }
}

pub fn ai_tool_execute(
    terminal_id: u32,
    call_id: String,
    command: String,
    current_shell: bool,
) -> Result<String, String> {
    use cterm_core::ai_terminal::ShellScope;

    let scope = if current_shell {
        ShellScope::Current
    } else {
        ShellScope::Subshell
    };
    crate::api::terminal::session_by_id(terminal_id)
        .ok_or_else(|| cterm_core::i18n::tr("目标终端已关闭，请重新发起请求"))?
        .ai_execute_with_scope(&call_id, &command, scope)
}

pub fn ai_tool_read_screen(terminal_id: u32, scrollback_offset: u32) -> Result<String, String> {
    crate::api::terminal::session_by_id(terminal_id)
        .ok_or_else(|| cterm_core::i18n::tr("目标终端已关闭，请重新发起请求"))?
        .ai_read_screen(scrollback_offset)
}

pub fn ai_tool_send_input(terminal_id: u32, text: String) -> Result<String, String> {
    crate::api::terminal::session_by_id(terminal_id)
        .ok_or_else(|| cterm_core::i18n::tr("目标终端已关闭，请重新发起请求"))?
        .ai_send_input(&text)?;
    Ok(serde_json::json!({"status": "sent", "output": ""}).to_string())
}

#[frb(sync)]
pub fn ai_tool_can_auto_execute(arguments_json: String) -> bool {
    cterm_core::ai::tool_arguments_allow_auto_execute(&arguments_json)
}

#[frb(sync)]
pub fn ai_tool_cancel(terminal_id: u32, call_id: String) {
    if let Some(session) = crate::api::terminal::session_by_id(terminal_id) {
        session.ai_cancel(&call_id);
    }
}

#[frb(sync)]
pub fn ai_history_load() -> Result<String, String> {
    cterm_core::ai_history::load()
}

#[frb(sync)]
pub fn ai_history_save(json: String) -> Result<(), String> {
    cterm_core::ai_history::save(&json)
}

#[frb(sync)]
pub fn ai_history_resume(messages_json: String) -> Result<String, String> {
    cterm_core::ai_history::resume(&messages_json)
}
