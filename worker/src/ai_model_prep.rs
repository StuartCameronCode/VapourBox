//! `--prepare-ai-model <add-on id>` (task #171): build a model's compiled
//! Core ML model into the app's Core ML model cache before the first job or
//! preview needs it.
//!
//! Core ML compiles CodeFormer for 40-45 s on an M1, in every process that
//! opens it; with the cache that is paid once. The app runs this in the
//! background when CodeFormer is chosen, so even the first preview starts
//! quickly. It runs the same session code a job does
//! (`face_restore.prepare` -> `face_restore.restorer_runner`), with the model
//! path written exactly as the script generator writes it, so the entry it
//! leaves is the one the job looks up (ONNX Runtime keys its cache by path).
//! A job started meanwhile waits on the cache's lock and then loads it.
//!
//! The cache's directory and size limit come from the environment the app
//! gives the worker (`VAPOURBOX_COREML_CACHE_DIR`,
//! `VAPOURBOX_COREML_CACHE_MAX_MB`), which vspipe inherits.

use std::collections::HashMap;
use std::path::Path;
use std::time::Duration;

use crate::addons::{self, AddonState, AI_RUNTIME};
use crate::gpu_plugin::{py_str, run_vspipe_probe};
use crate::models::FaceRestoreModel;

/// The environment variable naming the cache directory (unset or empty: off).
pub const COREML_CACHE_DIR_ENV: &str = "VAPOURBOX_COREML_CACHE_DIR";

/// A compile is 40-45 s on an M1 when nothing else runs; give a slow or busy
/// Mac room, but never hang the app's background task.
const PREPARE_TIMEOUT: Duration = Duration::from_secs(15 * 60);

/// Prefix of the line carrying the result.
const RESULT: &str = "AI_MODEL_PREP_RESULT:";

const FACE_MODELS: [FaceRestoreModel; 3] =
    [FaceRestoreModel::RestoreFormer, FaceRestoreModel::Gfpgan, FaceRestoreModel::CodeFormer];

/// The face model whose own file is in add-on `id` (the base add-on holds
/// RestoreFormer++).
pub fn face_model_for_addon(id: &str) -> Option<FaceRestoreModel> {
    FACE_MODELS.iter().copied().find(|m| m.addon() == id)
}

/// The script: the job's import path, then `face_restore.prepare`.
pub fn prepare_script(templates_dir: &Path, ai_runtime_dir: &Path, model: FaceRestoreModel, restorer: &Path) -> String {
    format!(
        "import sys, json\n\
         sys.path.insert(0, {templates})\n\
         import ai_runtime\n\
         ai_runtime.setup({runtime})\n\
         import face_restore\n\
         result = face_restore.prepare({model:?}, {restorer})\n\
         print('{RESULT}' + json.dumps(result), file=sys.stderr, flush=True)\n\
         import vapoursynth as vs\n\
         vs.core.std.BlankClip(width=16, height=16, length=1).set_output()\n",
        templates = py_str(templates_dir),
        runtime = py_str(ai_runtime_dir),
        model = model.script_name(),
        restorer = py_str(restorer),
    )
}

fn failure(error: impl Into<String>) -> serde_json::Value {
    serde_json::json!({"prepared": false, "error": error.into()})
}

/// The JSON for a finished run: the script's result, or why there is none.
pub fn result_json(success: bool, status: &str, stderr: &str) -> serde_json::Value {
    let result = stderr
        .lines()
        .filter_map(|l| l.trim().strip_prefix(RESULT))
        .last()
        .and_then(|j| serde_json::from_str::<serde_json::Value>(j).ok());
    match (success, result) {
        (true, Some(mut r)) => {
            r["prepared"] = serde_json::Value::Bool(true);
            r
        }
        _ => {
            let last = stderr
                .lines()
                .map(str::trim)
                .filter(|l| l.contains("Error") || l.contains("error"))
                .last()
                .map(|l| l.chars().take(400).collect::<String>());
            failure(last.unwrap_or_else(|| format!("vspipe exited with {status}")))
        }
    }
}

/// Prepare add-on `id`'s model. Always returns JSON
/// (`{"prepared": bool, "error"?, "provider"?, "coremlCache"?, "note"?}`).
pub fn prepare(
    id: &str,
    addons_root: &Path,
    platform: &str,
    vspipe: &Path,
    templates_dir: &Path,
    env: &HashMap<String, String>,
) -> serde_json::Value {
    let Some(model) = face_model_for_addon(id) else {
        return failure(format!("{id} has no model to prepare"));
    };
    if std::env::var(COREML_CACHE_DIR_ENV).map(|v| v.trim().is_empty()).unwrap_or(true) {
        return failure("the Core ML model cache is off");
    }
    for need in [AI_RUNTIME, id] {
        if addons::state(addons_root, need, platform) != AddonState::Installed {
            return failure(format!("the {need} add-on is not installed"));
        }
    }
    let restorer = addons::addon_dir(addons_root, id).join(model.file());
    let script = prepare_script(templates_dir, &addons::addon_dir(addons_root, AI_RUNTIME), model, &restorer);
    let tmp = std::env::temp_dir().join(format!("vapourbox_prepare_{}_{}.vpy", id, std::process::id()));
    if let Err(e) = std::fs::write(&tmp, script) {
        return failure(format!("could not write the script: {e}"));
    }
    let outcome = run_vspipe_probe(vspipe, &tmp, env, &["-s", "0", "-e", "0"], PREPARE_TIMEOUT);
    let _ = std::fs::remove_file(&tmp);
    match outcome {
        Ok((exit, _)) if exit.timed_out => {
            failure(format!("did not finish within {} s", PREPARE_TIMEOUT.as_secs()))
        }
        Ok((exit, stderr)) => result_json(exit.success, &exit.status, &stderr),
        Err(e) => failure(format!("could not run vspipe: {e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_face_model_is_found_by_its_addon() {
        for m in FACE_MODELS {
            assert_eq!(face_model_for_addon(m.addon()), Some(m));
        }
        assert_eq!(face_model_for_addon(AI_RUNTIME), None);
        assert_eq!(face_model_for_addon("colorize-ddcolor"), None);
    }

    /// The restorer path is written as the script generator writes it
    /// (`py_str(addon_dir(root, id).join(file))`): ONNX Runtime keys its
    /// cache by that string, so a different spelling would build an entry no
    /// job reads.
    #[test]
    fn the_script_names_the_model_as_a_job_does() {
        let root = Path::new("/addons");
        let m = FaceRestoreModel::CodeFormer;
        let restorer = addons::addon_dir(root, m.addon()).join(m.file());
        let s = prepare_script(Path::new("/t"), &addons::addon_dir(root, AI_RUNTIME), m, &restorer);
        assert!(s.contains(&format!("face_restore.prepare(\"codeformer\", {})", py_str(&restorer))), "{s}");
        assert!(s.contains("import ai_runtime\nai_runtime.setup("), "{s}");
    }

    #[test]
    fn results_are_read_from_the_marker_line() {
        let ok = result_json(
            true,
            "",
            "noise\nAI_MODEL_PREP_RESULT:{\"provider\": \"CoreMLExecutionProvider\", \"coremlCache\": {\"state\": \"built\"}}\n",
        );
        assert_eq!(ok["prepared"], true);
        assert_eq!(ok["coremlCache"]["state"], "built");
        let bad = result_json(false, "1", "Traceback\nRuntimeError: no\n");
        assert_eq!(bad["prepared"], false);
        assert_eq!(bad["error"], "RuntimeError: no");
        let silent = result_json(false, "signal 11 (SIGSEGV)", "");
        assert_eq!(silent["error"], "vspipe exited with signal 11 (SIGSEGV)");
    }
}
