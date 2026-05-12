use anyhow::bail;
use anyhow::Context;
use anyhow::Result;
use chrono::DateTime;
use chrono::Datelike;
use chrono::Duration as ChronoDuration;
use chrono::Local;
use chrono::Timelike;
use chrono::Utc;
use codex_protocol::ThreadId;
use serde::Deserialize;
use serde::Serialize;
use std::collections::BTreeSet;
use std::fmt;
use std::path::PathBuf;
use std::str::FromStr;
use uuid::Uuid;

const CRON_FIELD_COUNT: usize = 5;
const MAX_LOOKAHEAD_MINUTES: i64 = 60 * 24 * 366 * 5;

pub fn scheduled_tasks_filename() -> &'static str {
    "scheduled_tasks.json"
}

pub fn default_timezone() -> String {
    Local::now().offset().to_string()
}

pub fn generate_task_id() -> String {
    Uuid::new_v4().simple().to_string()[..8].to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledTaskFileFormat {
    #[serde(default = "ScheduledTaskFileFormat::default_version")]
    pub version: u32,
    #[serde(default)]
    pub tasks: Vec<ScheduledTask>,
}

impl Default for ScheduledTaskFileFormat {
    fn default() -> Self {
        Self {
            version: Self::default_version(),
            tasks: Vec::new(),
        }
    }
}

impl ScheduledTaskFileFormat {
    const fn default_version() -> u32 {
        1
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledTaskBook {
    #[serde(default)]
    pub tasks: Vec<ScheduledTask>,
}

impl Default for ScheduledTaskBook {
    fn default() -> Self {
        Self { tasks: Vec::new() }
    }
}

impl ScheduledTaskBook {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn list(&self) -> Vec<ScheduledTask> {
        let mut tasks = self.tasks.clone();
        tasks.sort_by(|left, right| {
            left.next_run_at
                .cmp(&right.next_run_at)
                .then_with(|| left.created_at.cmp(&right.created_at))
                .then_with(|| left.id.cmp(&right.id))
        });
        tasks
    }

    pub fn list_for_thread(&self, thread_id: ThreadId) -> Vec<ScheduledTask> {
        self.list()
            .into_iter()
            .filter(|task| task.thread_id == thread_id)
            .collect()
    }

    pub fn add_task(&mut self, task: ScheduledTask) {
        self.tasks.retain(|existing| existing.id != task.id);
        self.tasks.push(task);
    }

    pub fn delete_task(&mut self, id: &str) -> Option<ScheduledTask> {
        self.tasks
            .iter()
            .position(|task| task.id == id)
            .map(|position| self.tasks.remove(position))
    }

    pub fn delete_task_for_thread(
        &mut self,
        thread_id: ThreadId,
        id: &str,
    ) -> Option<ScheduledTask> {
        self.tasks
            .iter()
            .position(|task| task.id == id && task.thread_id == thread_id)
            .map(|position| self.tasks.remove(position))
    }

    pub fn find_task(&self, id: &str) -> Option<&ScheduledTask> {
        self.tasks.iter().find(|task| task.id == id)
    }

    pub fn find_task_mut(&mut self, id: &str) -> Option<&mut ScheduledTask> {
        self.tasks.iter_mut().find(|task| task.id == id)
    }

    pub fn take_due_tasks(
        &mut self,
        now: DateTime<Utc>,
        thread_filter: Option<ThreadId>,
    ) -> Result<Vec<ScheduledTask>> {
        let mut kept = Vec::with_capacity(self.tasks.len());
        let mut due = Vec::new();

        for mut task in self.tasks.drain(..) {
            if thread_filter.is_some_and(|filter| task.thread_id != filter) {
                kept.push(task);
                continue;
            }
            if task.next_run_at > now {
                kept.push(task);
                continue;
            }

            let keep = task.advance_after_fire(now)?;
            due.push(task.clone());
            if keep {
                kept.push(task);
            }
        }

        due.sort_by(|left, right| {
            left.next_run_at
                .cmp(&right.next_run_at)
                .then_with(|| left.created_at.cmp(&right.created_at))
                .then_with(|| left.id.cmp(&right.id))
        });
        self.tasks = kept;
        Ok(due)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ScheduleSpec {
    Cron { expression: String },
}

impl ScheduleSpec {
    pub fn cron(expression: impl Into<String>) -> Self {
        Self::Cron {
            expression: expression.into(),
        }
    }

    pub fn next_run_after(&self, after: DateTime<Utc>) -> Result<Option<DateTime<Utc>>> {
        match self {
            Self::Cron { expression } => CronSchedule::from_str(expression)?
                .next_run_after(after)
                .context("failed to compute next cron run"),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledTask {
    pub id: String,
    pub thread_id: ThreadId,
    pub cwd: PathBuf,
    pub prompt: String,
    pub schedule: ScheduleSpec,
    pub recurring: bool,
    pub durable: bool,
    pub timezone: String,
    pub created_at: DateTime<Utc>,
    pub next_run_at: DateTime<Utc>,
    pub last_run_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub run_count: u64,
}

impl ScheduledTask {
    pub fn create(
        thread_id: ThreadId,
        cwd: PathBuf,
        prompt: String,
        cron_expression: String,
        recurring: bool,
        durable: bool,
    ) -> Result<Self> {
        let now = Utc::now();
        Self::create_at(
            now,
            thread_id,
            cwd,
            prompt,
            cron_expression,
            recurring,
            durable,
        )
    }

    pub fn create_at(
        now: DateTime<Utc>,
        thread_id: ThreadId,
        cwd: PathBuf,
        prompt: String,
        cron_expression: String,
        recurring: bool,
        durable: bool,
    ) -> Result<Self> {
        let schedule = ScheduleSpec::cron(cron_expression);
        let next_run_at = schedule
            .next_run_after(now)?
            .ok_or_else(|| anyhow::anyhow!("cron expression does not produce a future run"))?;
        Ok(Self {
            id: generate_task_id(),
            thread_id,
            cwd,
            prompt,
            schedule,
            recurring,
            durable,
            timezone: default_timezone(),
            created_at: now,
            next_run_at,
            last_run_at: None,
            last_error: None,
            run_count: 0,
        })
    }

    pub fn is_due(&self, now: DateTime<Utc>) -> bool {
        self.next_run_at <= now
    }

    pub fn advance_after_fire(&mut self, now: DateTime<Utc>) -> Result<bool> {
        self.last_run_at = Some(now);
        self.run_count = self.run_count.saturating_add(1);
        self.last_error = None;
        if !self.recurring {
            return Ok(false);
        }

        match self.schedule.next_run_after(now)? {
            Some(next_run_at) => {
                self.next_run_at = next_run_at;
                Ok(true)
            }
            None => Ok(false),
        }
    }

    pub fn with_last_error(mut self, error: impl Into<String>) -> Self {
        self.last_error = Some(error.into());
        self
    }

    pub fn summary(&self) -> ScheduledTaskSummary {
        ScheduledTaskSummary {
            id: self.id.clone(),
            thread_id: self.thread_id,
            cwd: self.cwd.clone(),
            prompt: self.prompt.clone(),
            schedule: self.schedule.clone(),
            recurring: self.recurring,
            durable: self.durable,
            timezone: self.timezone.clone(),
            created_at: self.created_at,
            next_run_at: self.next_run_at,
            last_run_at: self.last_run_at,
            last_error: self.last_error.clone(),
            run_count: self.run_count,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledTaskSummary {
    pub id: String,
    pub thread_id: ThreadId,
    pub cwd: PathBuf,
    pub prompt: String,
    pub schedule: ScheduleSpec,
    pub recurring: bool,
    pub durable: bool,
    pub timezone: String,
    pub created_at: DateTime<Utc>,
    pub next_run_at: DateTime<Utc>,
    pub last_run_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub run_count: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledTaskCreation {
    pub thread_id: ThreadId,
    pub cwd: PathBuf,
    pub prompt: String,
    pub cron: String,
    #[serde(default = "ScheduledTaskCreation::default_recurring")]
    pub recurring: bool,
    #[serde(default)]
    pub durable: bool,
}

impl ScheduledTaskCreation {
    const fn default_recurring() -> bool {
        true
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CronSchedule {
    minute: CronField,
    hour: CronField,
    day_of_month: CronField,
    month: CronField,
    day_of_week: CronField,
}

impl fmt::Display for CronSchedule {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("cron schedule")
    }
}

impl FromStr for CronSchedule {
    type Err = anyhow::Error;

    fn from_str(expr: &str) -> Result<Self> {
        let fields = expr.split_whitespace().collect::<Vec<_>>();
        if fields.len() != CRON_FIELD_COUNT {
            bail!(
                "cron expression must have 5 fields: minute hour day-of-month month day-of-week"
            );
        }

        Ok(Self {
            minute: parse_cron_field(fields[0], 0, 59, normalize_identity)?,
            hour: parse_cron_field(fields[1], 0, 23, normalize_identity)?,
            day_of_month: parse_cron_field(fields[2], 1, 31, normalize_identity)?,
            month: parse_cron_field(fields[3], 1, 12, normalize_identity)?,
            day_of_week: parse_cron_field(fields[4], 0, 7, normalize_day_of_week)?,
        })
    }
}

impl CronSchedule {
    pub fn next_run_after(&self, after: DateTime<Utc>) -> Result<Option<DateTime<Utc>>> {
        let mut candidate = after.with_timezone(&Local) + ChronoDuration::minutes(1);
        candidate = truncate_to_minute(candidate);

        for _ in 0..MAX_LOOKAHEAD_MINUTES {
            if self.matches(candidate) {
                return Ok(Some(candidate.with_timezone(&Utc)));
            }
            candidate = candidate + ChronoDuration::minutes(1);
        }

        Ok(None)
    }

    fn matches(&self, candidate: DateTime<Local>) -> bool {
        if !self.minute.matches(candidate.minute()) {
            return false;
        }
        if !self.hour.matches(candidate.hour()) {
            return false;
        }
        if !self.month.matches(candidate.month()) {
            return false;
        }

        let dom_matches = self.day_of_month.matches(candidate.day());
        let dow_matches = self
            .day_of_week
            .matches(candidate.weekday().num_days_from_sunday());

        match (self.day_of_month.any, self.day_of_week.any) {
            (true, true) => true,
            (false, true) => dom_matches,
            (true, false) => dow_matches,
            (false, false) => dom_matches || dow_matches,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
struct CronField {
    any: bool,
    values: BTreeSet<u32>,
}

impl CronField {
    fn matches(&self, value: u32) -> bool {
        self.any || self.values.contains(&value)
    }
}

fn parse_cron_field(
    field: &str,
    min: u32,
    max: u32,
    normalize: impl Fn(u32) -> Result<u32>,
) -> Result<CronField> {
    let mut any = false;
    let mut values = BTreeSet::new();

    for raw_part in field.split(',') {
        let part = raw_part.trim();
        if part.is_empty() {
            bail!("cron field contains an empty segment");
        }
        if part == "*" {
            any = true;
            continue;
        }

        let (range_part, step) = match part.split_once('/') {
            Some((range_part, step_part)) => {
                let step = parse_u32(step_part.trim()).context("invalid cron step")?;
                if step == 0 {
                    bail!("cron step must be greater than zero");
                }
                (range_part.trim(), Some(step))
            }
            None => (part, None),
        };

        let (start, end) = if range_part == "*" {
            (min, max)
        } else if let Some((start, end)) = range_part.split_once('-') {
            (
                parse_u32(start.trim()).context("invalid cron range start")?,
                parse_u32(end.trim()).context("invalid cron range end")?,
            )
        } else {
            let value = parse_u32(range_part).context("invalid cron field value")?;
            (value, value)
        };

        if start < min || end > max {
            bail!("cron field value out of range");
        }
        if start > end {
            bail!("cron range start must be <= end");
        }

        let step = step.unwrap_or(1);
        let mut current = start;
        loop {
            values.insert(normalize(current)?);
            match current.checked_add(step) {
                Some(next) if next <= end => current = next,
                _ => break,
            }
        }
    }

    Ok(CronField { any, values })
}

fn parse_u32(value: &str) -> Result<u32> {
    u32::from_str(value).map_err(|err| err.into())
}

fn normalize_identity(value: u32) -> Result<u32> {
    Ok(value)
}

fn normalize_day_of_week(value: u32) -> Result<u32> {
    match value {
        0 => Ok(0),
        7 => Ok(0),
        1..=6 => Ok(value),
        _ => bail!("day-of-week must be between 0 and 7"),
    }
}

fn truncate_to_minute(candidate: DateTime<Local>) -> DateTime<Local> {
    candidate
        - ChronoDuration::seconds(i64::from(candidate.second()))
        - ChronoDuration::nanoseconds(i64::from(candidate.nanosecond()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;
    use pretty_assertions::assert_eq;

    #[test]
    fn cron_schedule_parses_and_finds_next_time() {
        let schedule = CronSchedule::from_str("*/15 * * * *").expect("parse cron");
        let after = Local
            .with_ymd_and_hms(2026, 5, 12, 10, 7, 0)
            .single()
            .expect("local time");
        let next = schedule
            .next_run_after(after.with_timezone(&Utc))
            .expect("next run")
            .expect("some");

        assert_eq!(next.with_timezone(&Local).minute(), 15);
    }

    #[test]
    fn scheduled_task_creation_uses_future_run() {
        let thread_id = ThreadId::default();
        let task = ScheduledTask::create_at(
            Utc::now(),
            thread_id,
            PathBuf::from("/tmp/project"),
            "check build".to_string(),
            "*/10 * * * *".to_string(),
            true,
            true,
        )
        .expect("task");

        assert_eq!(task.prompt, "check build");
        assert!(task.next_run_at > task.created_at);
        assert!(task.recurring);
        assert!(task.durable);
    }
}
