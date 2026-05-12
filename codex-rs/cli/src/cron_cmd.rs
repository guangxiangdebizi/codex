use std::path::PathBuf;
use std::process::Stdio;

use anyhow::Context;
use anyhow::Result;
use anyhow::bail;
use chrono::Utc;
use clap::Parser;
use codex_core::config::find_codex_home;
use codex_protocol::ThreadId;
use codex_scheduled_tasks::PersistentScheduledTaskStore;
use codex_scheduled_tasks::ScheduledTask;
use serde::Serialize;
use tokio::process::Command;

#[derive(Debug, Parser)]
#[command(bin_name = "codex cron")]
pub struct CronCli {
    #[command(subcommand)]
    subcommand: CronSubcommand,
}

#[derive(Debug, clap::Subcommand)]
enum CronSubcommand {
    /// Create a durable scheduled prompt.
    Create(CreateArgs),

    /// List durable scheduled prompts.
    List(ListArgs),

    /// Delete a durable scheduled prompt.
    Delete(DeleteArgs),

    /// Run one durability tick and fire due prompts.
    Tick,

    /// Keep ticking on a fixed interval.
    Daemon(DaemonArgs),
}

#[derive(Debug, Parser)]
#[command(override_usage = "codex cron create --thread-id <THREAD_ID> --cron <EXPR> [OPTIONS] <PROMPT>")]
struct CreateArgs {
    #[arg(long = "thread-id")]
    thread_id: String,

    #[arg(long)]
    cron: String,

    #[arg(long = "cwd")]
    cwd: Option<PathBuf>,

    #[arg(long = "once", default_value_t = false)]
    once: bool,

    /// Durable tasks are the only kind the standalone CLI can create.
    #[arg(long = "durable", default_value_t = true)]
    durable: bool,

    /// Prompt to inject when the task becomes due.
    prompt: String,
}

#[derive(Debug, Parser)]
struct ListArgs {
    #[arg(long = "thread-id")]
    thread_id: Option<String>,
}

#[derive(Debug, Parser)]
struct DeleteArgs {
    id: String,
}

#[derive(Debug, Parser)]
struct DaemonArgs {
    #[arg(long = "interval-seconds", default_value_t = 60)]
    interval_seconds: u64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct CronTickResult {
    id: String,
    thread_id: ThreadId,
    cwd: PathBuf,
    status: String,
    exit_code: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct CronTickOutput {
    fired: Vec<CronTickResult>,
}

impl CronCli {
    pub async fn run(self) -> Result<()> {
        match self.subcommand {
            CronSubcommand::Create(args) => run_create(args).await?,
            CronSubcommand::List(args) => run_list(args).await?,
            CronSubcommand::Delete(args) => run_delete(args).await?,
            CronSubcommand::Tick => run_tick().await?,
            CronSubcommand::Daemon(args) => run_daemon(args).await?,
        }

        Ok(())
    }
}

async fn run_create(args: CreateArgs) -> Result<()> {
    if !args.durable {
        bail!("the standalone CLI only creates durable scheduled tasks");
    }
    if args.prompt.trim().is_empty() {
        bail!("scheduled prompt cannot be empty");
    }

    let thread_id = ThreadId::from_string(&args.thread_id)
        .with_context(|| format!("invalid thread id `{}`", args.thread_id))?;
    let cwd = normalize_cwd(args.cwd)?;
    let task = ScheduledTask::create(
        thread_id,
        cwd,
        args.prompt,
        args.cron,
        /*recurring*/ !args.once,
        /*durable*/ true,
    )?;

    let store = durable_task_store().await?;
    let mut book = store.load().await?;
    book.add_task(task.clone());
    store.save(&book).await?;

    println!("{}", serde_json::to_string_pretty(&task)?);
    Ok(())
}

async fn run_list(args: ListArgs) -> Result<()> {
    let store = durable_task_store().await?;
    let book = store.load().await?;
    let tasks = match args.thread_id {
        Some(thread_id) => {
            let thread_id = ThreadId::from_string(&thread_id)
                .with_context(|| format!("invalid thread id `{thread_id}`"))?;
            book.list_for_thread(thread_id)
        }
        None => book.list(),
    };

    println!(
        "{}",
        serde_json::to_string_pretty(&serde_json::json!({ "tasks": tasks }))?
    );
    Ok(())
}

async fn run_delete(args: DeleteArgs) -> Result<()> {
    let store = durable_task_store().await?;
    let mut book = store.load().await?;
    let removed = book.delete_task(&args.id);
    if removed.is_none() {
        bail!("scheduled task `{}` was not found", args.id);
    }
    store.save(&book).await?;

    println!(
        "{}",
        serde_json::to_string_pretty(&serde_json::json!({
            "deleted": true,
            "task": removed,
        }))?
    );
    Ok(())
}

async fn run_tick() -> Result<()> {
    let store = durable_task_store().await?;
    let now = Utc::now();
    let mut book = store.load().await?;
    let due_tasks = book.take_due_tasks(now, None)?;
    store.save(&book).await?;

    let mut fired = Vec::with_capacity(due_tasks.len());
    for task in due_tasks {
        fired.push(execute_task(task).await);
    }

    println!(
        "{}",
        serde_json::to_string_pretty(&CronTickOutput { fired })?
    );
    Ok(())
}

async fn run_daemon(args: DaemonArgs) -> Result<()> {
    let interval = std::time::Duration::from_secs(args.interval_seconds.max(1));
    let mut tick = tokio::time::interval(interval);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => return Ok(()),
            _ = tick.tick() => {
                if let Err(err) = run_tick().await {
                    eprintln!("cron tick failed: {err}");
                }
            }
        }
    }
}

async fn execute_task(task: ScheduledTask) -> CronTickResult {
    let mut command = match std::env::current_exe() {
        Ok(path) => Command::new(path),
        Err(err) => {
            return CronTickResult {
                id: task.id,
                thread_id: task.thread_id,
                cwd: task.cwd,
                status: "spawn_failed".to_string(),
                exit_code: None,
                error: Some(format!("failed to resolve current executable: {err}")),
            };
        }
    };

    command
        .arg("exec")
        .arg("--skip-git-repo-check")
        .arg("resume")
        .arg(task.thread_id.to_string())
        .arg(task.prompt.clone())
        .current_dir(&task.cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());

    match command.status().await {
        Ok(status) if status.success() => CronTickResult {
            id: task.id,
            thread_id: task.thread_id,
            cwd: task.cwd,
            status: "ok".to_string(),
            exit_code: status.code(),
            error: None,
        },
        Ok(status) => CronTickResult {
            id: task.id,
            thread_id: task.thread_id,
            cwd: task.cwd,
            status: "failed".to_string(),
            exit_code: status.code(),
            error: Some(format!("child exited with status {status}")),
        },
        Err(err) => CronTickResult {
            id: task.id,
            thread_id: task.thread_id,
            cwd: task.cwd,
            status: "spawn_failed".to_string(),
            exit_code: None,
            error: Some(err.to_string()),
        },
    }
}

async fn durable_task_store() -> Result<PersistentScheduledTaskStore> {
    let codex_home = find_codex_home().context("failed to resolve CODEX_HOME")?;
    Ok(PersistentScheduledTaskStore::for_codex_home(codex_home.as_path()))
}

fn normalize_cwd(cwd: Option<PathBuf>) -> Result<PathBuf> {
    let current_dir = std::env::current_dir().context("failed to resolve current directory")?;
    Ok(match cwd {
        Some(path) if path.is_absolute() => path,
        Some(path) => current_dir.join(path),
        None => current_dir,
    })
}
