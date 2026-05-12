use crate::model::ScheduledTaskBook;
use crate::model::ScheduledTaskFileFormat;
use crate::model::scheduled_tasks_filename;
use anyhow::Context;
use anyhow::Result;
use std::path::Path;
use std::path::PathBuf;
use tokio::fs;

#[derive(Debug, Clone)]
pub struct PersistentScheduledTaskStore {
    path: PathBuf,
}

impl PersistentScheduledTaskStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    pub fn path(&self) -> &Path {
        self.path.as_path()
    }

    pub fn for_codex_home(codex_home: &Path) -> Self {
        Self::new(codex_home.join(scheduled_tasks_filename()))
    }

    pub async fn load(&self) -> Result<ScheduledTaskBook> {
        match fs::read_to_string(&self.path).await {
            Ok(contents) => {
                let file: ScheduledTaskFileFormat = serde_json::from_str(&contents)
                    .with_context(|| format!("failed to parse {}", self.path.display()))?;
                Ok(ScheduledTaskBook {
                    tasks: file.tasks,
                })
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(ScheduledTaskBook::new()),
            Err(err) => Err(err).with_context(|| format!("failed to read {}", self.path.display())),
        }
    }

    pub async fn save(&self, book: &ScheduledTaskBook) -> Result<()> {
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent)
                .await
                .with_context(|| format!("failed to create {}", parent.display()))?;
        }

        let file = ScheduledTaskFileFormat {
            version: 1,
            tasks: book.tasks.clone(),
        };
        let contents = serde_json::to_vec_pretty(&file).context("failed to serialize tasks")?;
        let temp_path = self.path.with_extension(format!(
            "{}.tmp",
            uuid::Uuid::new_v4().simple()
        ));
        fs::write(&temp_path, contents)
            .await
            .with_context(|| format!("failed to write {}", temp_path.display()))?;
        let _ = fs::remove_file(&self.path).await;
        fs::rename(&temp_path, &self.path)
            .await
            .with_context(|| format!("failed to move {} into place", self.path.display()))?;
        Ok(())
    }
}
