use crate::function_tool::FunctionCallError;
use crate::tools::context::FunctionToolOutput;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolPayload;
use crate::tools::handlers::cron_spec::CRON_CREATE_TOOL_NAME;
use crate::tools::handlers::cron_spec::CRON_DELETE_TOOL_NAME;
use crate::tools::handlers::cron_spec::CRON_LIST_TOOL_NAME;
use crate::tools::handlers::cron_spec::CronCreateArgs;
use crate::tools::handlers::cron_spec::CronCreateResult;
use crate::tools::handlers::cron_spec::CronDeleteArgs;
use crate::tools::handlers::cron_spec::CronDeleteResult;
use crate::tools::handlers::cron_spec::CronListResult;
use crate::tools::handlers::cron_spec::create_cron_create_tool;
use crate::tools::handlers::cron_spec::create_cron_delete_tool;
use crate::tools::handlers::cron_spec::create_cron_list_tool;
use crate::tools::handlers::parse_arguments;
use crate::tools::registry::ToolHandler;
use codex_scheduled_tasks::PersistentScheduledTaskStore;
use codex_scheduled_tasks::ScheduledTask;
use codex_tools::ToolName;
use codex_tools::ToolSpec;

pub struct CronCreateHandler;
pub struct CronListHandler;
pub struct CronDeleteHandler;

impl ToolHandler for CronCreateHandler {
    type Output = FunctionToolOutput;

    fn tool_name(&self) -> ToolName {
        ToolName::plain(CRON_CREATE_TOOL_NAME)
    }

    fn spec(&self) -> Option<ToolSpec> {
        Some(create_cron_create_tool())
    }

    async fn handle(&self, invocation: ToolInvocation) -> Result<Self::Output, FunctionCallError> {
        let ToolInvocation {
            session,
            turn,
            payload,
            ..
        } = invocation;

        ensure_root_thread(&turn)?;

        let arguments = function_arguments(payload, CRON_CREATE_TOOL_NAME)?;
        let args: CronCreateArgs = parse_arguments(&arguments)?;
        let task = ScheduledTask::create(
            session.thread_id(),
            turn.cwd.to_path_buf(),
            args.prompt,
            args.cron,
            args.recurring,
            args.durable,
        )
        .map_err(|err| FunctionCallError::RespondToModel(format!("{CRON_CREATE_TOOL_NAME} failed: {err}")))?;

        let stored_in = if task.durable {
            let store = PersistentScheduledTaskStore::for_codex_home(turn.config.codex_home.as_path());
            let mut book = store
                .load()
                .await
                .map_err(|err| FunctionCallError::RespondToModel(format!(
                    "failed to load durable scheduled tasks: {err}"
                )))?;
            book.add_task(task.clone());
            store
                .save(&book)
                .await
                .map_err(|err| FunctionCallError::Fatal(format!(
                    "failed to save durable scheduled tasks: {err}"
                )))?;
            "durable".to_string()
        } else {
            session.add_session_scheduled_task(task.clone()).await;
            "session".to_string()
        };

        let response = CronCreateResult { task, stored_in };
        Ok(FunctionToolOutput::from_text(
            serde_json::to_string(&response).map_err(|err| {
                FunctionCallError::Fatal(format!(
                    "failed to serialize {CRON_CREATE_TOOL_NAME} response: {err}"
                ))
            })?,
            Some(true),
        ))
    }
}

impl ToolHandler for CronListHandler {
    type Output = FunctionToolOutput;

    fn tool_name(&self) -> ToolName {
        ToolName::plain(CRON_LIST_TOOL_NAME)
    }

    fn spec(&self) -> Option<ToolSpec> {
        Some(create_cron_list_tool())
    }

    async fn handle(&self, invocation: ToolInvocation) -> Result<Self::Output, FunctionCallError> {
        let ToolInvocation {
            session,
            turn,
            payload,
            ..
        } = invocation;

        ensure_root_thread(&turn)?;
        function_arguments(payload, CRON_LIST_TOOL_NAME)?;

        let mut tasks = session.take_session_scheduled_tasks().await;
        let store = PersistentScheduledTaskStore::for_codex_home(turn.config.codex_home.as_path());
        let mut durable_tasks = store
            .load()
            .await
            .map_err(|err| FunctionCallError::RespondToModel(format!(
                "failed to load durable scheduled tasks: {err}"
            )))?
            .list_for_thread(session.thread_id());
        tasks.append(&mut durable_tasks);
        tasks.sort_by(|left, right| {
            left.next_run_at
                .cmp(&right.next_run_at)
                .then_with(|| left.created_at.cmp(&right.created_at))
                .then_with(|| left.id.cmp(&right.id))
        });

        let response = CronListResult { tasks };
        Ok(FunctionToolOutput::from_text(
            serde_json::to_string(&response).map_err(|err| {
                FunctionCallError::Fatal(format!(
                    "failed to serialize {CRON_LIST_TOOL_NAME} response: {err}"
                ))
            })?,
            Some(true),
        ))
    }
}

impl ToolHandler for CronDeleteHandler {
    type Output = FunctionToolOutput;

    fn tool_name(&self) -> ToolName {
        ToolName::plain(CRON_DELETE_TOOL_NAME)
    }

    fn spec(&self) -> Option<ToolSpec> {
        Some(create_cron_delete_tool())
    }

    async fn handle(&self, invocation: ToolInvocation) -> Result<Self::Output, FunctionCallError> {
        let ToolInvocation {
            session,
            turn,
            payload,
            ..
        } = invocation;

        ensure_root_thread(&turn)?;

        let arguments = function_arguments(payload, CRON_DELETE_TOOL_NAME)?;
        let args: CronDeleteArgs = parse_arguments(&arguments)?;

        if let Some(task) = session.delete_session_scheduled_task(&args.id).await {
            let response = CronDeleteResult {
                deleted: true,
                stored_in: Some("session".to_string()),
                task: Some(task),
            };
            return Ok(FunctionToolOutput::from_text(
                serde_json::to_string(&response).map_err(|err| {
                    FunctionCallError::Fatal(format!(
                        "failed to serialize {CRON_DELETE_TOOL_NAME} response: {err}"
                    ))
                })?,
                Some(true),
            ));
        }

        let store = PersistentScheduledTaskStore::for_codex_home(turn.config.codex_home.as_path());
        let mut book = store
            .load()
            .await
            .map_err(|err| FunctionCallError::RespondToModel(format!(
                "failed to load durable scheduled tasks: {err}"
            )))?;
        let removed = book.delete_task_for_thread(session.thread_id(), &args.id);
        if removed.is_none() {
            return Err(FunctionCallError::RespondToModel(format!(
                "scheduled task `{}` was not found",
                args.id
            )));
        }

        store
            .save(&book)
            .await
            .map_err(|err| FunctionCallError::Fatal(format!(
                "failed to save durable scheduled tasks: {err}"
            )))?;

        let response = CronDeleteResult {
            deleted: true,
            stored_in: Some("durable".to_string()),
            task: removed,
        };
        Ok(FunctionToolOutput::from_text(
            serde_json::to_string(&response).map_err(|err| {
                FunctionCallError::Fatal(format!(
                    "failed to serialize {CRON_DELETE_TOOL_NAME} response: {err}"
                ))
            })?,
            Some(true),
        ))
    }
}

fn ensure_root_thread(turn: &crate::session::turn_context::TurnContext) -> Result<(), FunctionCallError> {
    if turn.session_source.is_non_root_agent() {
        Err(FunctionCallError::RespondToModel(
            "scheduled tasks can only be managed from the root thread".to_string(),
        ))
    } else {
        Ok(())
    }
}

fn function_arguments(
    payload: ToolPayload,
    tool_name: &str,
) -> Result<String, FunctionCallError> {
    match payload {
        ToolPayload::Function { arguments } => Ok(arguments),
        _ => Err(FunctionCallError::RespondToModel(format!(
            "{tool_name} handler received unsupported payload"
        ))),
    }
}
