//! Progress information and worker messages.

use serde::{Deserialize, Serialize};
use chrono::{DateTime, Utc};

/// Progress information reported by the worker process.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProgressInfo {
    /// Current frame being processed
    pub frame: i32,

    /// Total frames in the video
    pub total_frames: i32,

    /// Current processing speed in frames per second
    pub fps: f64,

    /// Estimated time remaining in seconds
    pub eta: f64,

    /// Frames the encoder has written, when it differs in meaning from
    /// `frame` (an encode's `frame` counts frames VapourSynth delivered,
    /// task #179). `None` = the same as `frame`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub encoded_frame: Option<i32>,
}

#[allow(dead_code)]
impl ProgressInfo {
    /// Create a new progress info.
    pub fn new(frame: i32, total_frames: i32, fps: f64, eta: f64) -> Self {
        Self {
            frame,
            total_frames,
            fps,
            eta,
            encoded_frame: None,
        }
    }

    /// The same, with the encoder's own count (see `encoded_frame`).
    pub fn with_encoded(mut self, encoded: i32) -> Self {
        self.encoded_frame = Some(encoded);
        self
    }

    /// Progress as a fraction (0.0 to 1.0).
    pub fn progress(&self) -> f64 {
        if self.total_frames <= 0 {
            return 0.0;
        }
        (self.frame as f64) / (self.total_frames as f64)
    }

    /// Progress as a percentage (0 to 100).
    pub fn percent_complete(&self) -> i32 {
        (self.progress() * 100.0).round() as i32
    }

    /// Formatted ETA string (e.g., "1h 23m 45s").
    pub fn eta_formatted(&self) -> String {
        if self.eta <= 0.0 || !self.eta.is_finite() {
            return "--".to_string();
        }

        let total_secs = self.eta as i64;
        let hours = total_secs / 3600;
        let minutes = (total_secs % 3600) / 60;
        let seconds = total_secs % 60;

        if hours > 0 {
            format!("{}h {:02}m {:02}s", hours, minutes, seconds)
        } else if minutes > 0 {
            format!("{}m {:02}s", minutes, seconds)
        } else {
            format!("{}s", seconds)
        }
    }

    /// Formatted FPS string.
    pub fn fps_formatted(&self) -> String {
        if self.fps <= 0.0 || !self.fps.is_finite() {
            return "-- fps".to_string();
        }
        format!("{:.1} fps", self.fps)
    }
}

/// Messages sent from worker to main app via stdout.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum WorkerMessage {
    /// Progress update
    Progress {
        frame: i32,
        #[serde(rename = "totalFrames")]
        total_frames: i32,
        fps: f64,
        eta: f64,
        #[serde(skip_serializing_if = "Option::is_none")]
        phase: Option<String>,
        /// Frames the encoder has written (task #179); absent = `frame`.
        #[serde(rename = "encodedFrame", default, skip_serializing_if = "Option::is_none")]
        encoded_frame: Option<i32>,
    },

    /// Log message
    Log {
        level: String,
        message: String,
    },

    /// Error message
    Error {
        message: String,
    },

    /// Job completion
    Complete {
        success: bool,
        #[serde(rename = "outputPath", skip_serializing_if = "Option::is_none")]
        output_path: Option<String>,
    },
}

impl WorkerMessage {
    /// Create a progress message.
    pub fn progress(info: &ProgressInfo) -> Self {
        WorkerMessage::Progress {
            frame: info.frame,
            total_frames: info.total_frames,
            fps: info.fps,
            eta: info.eta,
            phase: None,
            encoded_frame: info.encoded_frame,
        }
    }

    /// Create a progress message with a phase label.
    pub fn progress_with_phase(info: &ProgressInfo, phase: &str) -> Self {
        WorkerMessage::Progress {
            frame: info.frame,
            total_frames: info.total_frames,
            fps: info.fps,
            eta: info.eta,
            phase: Some(phase.to_string()),
            encoded_frame: info.encoded_frame,
        }
    }

    /// Create a log message.
    pub fn log(level: LogLevel, message: &str) -> Self {
        WorkerMessage::Log {
            level: level.as_str().to_string(),
            message: message.to_string(),
        }
    }

    /// Create an error message.
    pub fn error(message: &str) -> Self {
        WorkerMessage::Error {
            message: message.to_string(),
        }
    }

    /// Create a completion message.
    pub fn complete(success: bool, output_path: Option<&str>) -> Self {
        WorkerMessage::Complete {
            success,
            output_path: output_path.map(String::from),
        }
    }
}

/// Log message from worker.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[allow(dead_code)]
pub struct LogMessage {
    pub level: LogLevel,
    pub message: String,
    pub timestamp: DateTime<Utc>,
}

#[allow(dead_code)]
impl LogMessage {
    pub fn new(level: LogLevel, message: &str) -> Self {
        Self {
            level,
            message: message.to_string(),
            timestamp: Utc::now(),
        }
    }
}

/// Log levels.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Debug,
    Info,
    Warning,
    Error,
}

impl LogLevel {
    pub fn as_str(&self) -> &'static str {
        match self {
            LogLevel::Debug => "debug",
            LogLevel::Info => "info",
            LogLevel::Warning => "warning",
            LogLevel::Error => "error",
        }
    }
}

/// Processing state machine.
#[derive(Debug, Clone, PartialEq)]
#[allow(dead_code)]
pub enum ProcessingState {
    Idle,
    PreparingJob,
    Processing { progress: f64 },
    Cancelling,
    Completed { success: bool },
    Failed { error: String },
}

#[allow(dead_code)]
impl ProcessingState {
    /// Check if processing is active.
    pub fn is_active(&self) -> bool {
        matches!(
            self,
            ProcessingState::PreparingJob
                | ProcessingState::Processing { .. }
                | ProcessingState::Cancelling
        )
    }

    /// Check if cancellation is possible.
    pub fn can_cancel(&self) -> bool {
        matches!(
            self,
            ProcessingState::PreparingJob | ProcessingState::Processing { .. }
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The encoder's count rides beside the frame only when given (task
    /// #179), so every other progress message is unchanged on the wire.
    #[test]
    fn encoded_frame_is_sent_only_when_set() {
        let plain = serde_json::to_string(&WorkerMessage::progress(&ProgressInfo::new(5, 10, 2.0, 2.5))).unwrap();
        assert!(!plain.contains("encodedFrame"), "{plain}");
        let both = serde_json::to_string(&WorkerMessage::progress(
            &ProgressInfo::new(5, 10, 2.0, 2.5).with_encoded(3),
        ))
        .unwrap();
        assert!(both.contains("\"encodedFrame\":3"), "{both}");
        assert!(both.contains("\"frame\":5"), "{both}");
    }

    #[test]
    fn test_progress_info() {
        let info = ProgressInfo::new(500, 1000, 25.0, 20.0);
        assert_eq!(info.progress(), 0.5);
        assert_eq!(info.percent_complete(), 50);
        assert_eq!(info.eta_formatted(), "20s");
        assert_eq!(info.fps_formatted(), "25.0 fps");
    }

    #[test]
    fn test_percent_complete_rounds_instead_of_truncating() {
        // 995/1000 = 99.5% — should round to 100, not truncate to 99
        let info = ProgressInfo::new(995, 1000, 25.0, 1.0);
        assert_eq!(info.percent_complete(), 100);

        // 994/1000 = 99.4% — should round to 99
        let info = ProgressInfo::new(994, 1000, 25.0, 1.0);
        assert_eq!(info.percent_complete(), 99);

        // 1/1000 = 0.1% — should round to 0
        let info = ProgressInfo::new(1, 1000, 25.0, 100.0);
        assert_eq!(info.percent_complete(), 0);

        // 5/1000 = 0.5% — should round to 1
        let info = ProgressInfo::new(5, 1000, 25.0, 100.0);
        assert_eq!(info.percent_complete(), 1);
    }

    #[test]
    fn test_worker_message_serialization() {
        let msg = WorkerMessage::progress(&ProgressInfo::new(100, 1000, 30.0, 30.0));
        let json = serde_json::to_string(&msg).unwrap();
        assert!(json.contains("\"type\":\"progress\""));
        assert!(json.contains("\"frame\":100"));
        // phase should be omitted when None
        assert!(!json.contains("\"phase\""));
    }

    #[test]
    fn test_worker_message_with_phase() {
        let msg = WorkerMessage::progress_with_phase(
            &ProgressInfo::new(50, 100, 0.0, 0.0),
            "subtitles",
        );
        let json = serde_json::to_string(&msg).unwrap();
        assert!(json.contains("\"phase\":\"subtitles\""));
    }

    #[test]
    fn test_log_message_serialization() {
        let msg = WorkerMessage::log(LogLevel::Info, "Test message");
        let json = serde_json::to_string(&msg).unwrap();
        assert!(json.contains("\"type\":\"log\""));
        assert!(json.contains("\"level\":\"info\""));
    }
}
