use std::collections::BTreeMap;

use codex_scheduled_tasks::ScheduledTask;
use codex_tools::JsonSchema;
use codex_tools::ResponsesApiTool;
use codex_tools::ToolSpec;
use serde::Deserialize;

pub const CRON_CREATE_TOOL_NAME: &str = "cron_create";
pub const CRON_LIST_TOOL_NAME: &str = "cron_list";
pub const CRON_DELETE_TOOL_NAME: &str = "cron_delete";

#[derive(Debug, Clone, Deserialize)]
pub struct CronCreateArgs {
    pub cron: String,
    pub prompt: String,
    #[serde(default = "default_true")]
    pub recurring: bool,
    #[serde(default)]
    pub durable: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CronDeleteArgs {
    pub id: String,
}

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CronCreateResult {
    pub task: ScheduledTask,
    pub stored_in: String,
}

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CronListResult {
    pub tasks: Vec<ScheduledTask>,
}

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CronDeleteResult {
    pub deleted: bool,
    pub stored_in: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub task: Option<ScheduledTask>,
}

pub fn create_cron_create_tool() -> ToolSpec {
    let properties = BTreeMap::from([
        (
            "cron".to_string(),
            JsonSchema::string(Some(
                "Required. A 5-field local-time cron expression using minute hour day-of-month month day-of-week."
                    .to_string(),
            )),
        ),
        (
            "prompt".to_string(),
            JsonSchema::string(Some(
                "Required. The user-facing prompt to inject when the task becomes due.".to_string(),
            )),
        ),
        (
            "recurring".to_string(),
            JsonSchema::boolean(Some(
                "Whether the task should reschedule itself after it fires. Defaults to true."
                    .to_string(),
            )),
        ),
        (
            "durable".to_string(),
            JsonSchema::boolean(Some(
                "Whether the task should be persisted under CODEX_HOME and survive the current session."
                    .to_string(),
            )),
        ),
    ]);

    ToolSpec::Function(ResponsesApiTool {
        name: CRON_CREATE_TOOL_NAME.to_string(),
        description: "Create a scheduled prompt. Session-local tasks stay in memory for this thread; durable tasks are written to CODEX_HOME/scheduled_tasks.json and can be driven later by cron tick jobs."
            .to_string(),
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(
            properties,
            Some(vec!["cron".to_string(), "prompt".to_string()]),
            Some(false.into()),
        ),
        output_schema: None,
    })
}

pub fn create_cron_list_tool() -> ToolSpec {
    ToolSpec::Function(ResponsesApiTool {
        name: CRON_LIST_TOOL_NAME.to_string(),
        description: "List the scheduled prompts attached to this thread, including in-memory session tasks and durable tasks persisted for the same thread."
            .to_string(),
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(BTreeMap::new(), Some(Vec::new()), Some(false.into())),
        output_schema: None,
    })
}

pub fn create_cron_delete_tool() -> ToolSpec {
    let properties = BTreeMap::from([(
        "id".to_string(),
        JsonSchema::string(Some(
            "Required. The scheduled task id to remove.".to_string(),
        )),
    )]);

    ToolSpec::Function(ResponsesApiTool {
        name: CRON_DELETE_TOOL_NAME.to_string(),
        description: "Delete a scheduled prompt from the current thread's in-memory queue or from the durable store."
            .to_string(),
        strict: false,
        defer_loading: None,
        parameters: JsonSchema::object(properties, Some(vec!["id".to_string()]), Some(false.into())),
        output_schema: None,
    })
}

fn default_true() -> bool {
    true
}
