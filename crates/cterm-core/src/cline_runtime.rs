//! Install the pinned Node and Cline runtime in the user's CTerminal directory on first use.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use sha2::{Digest, Sha256};
use tokio::fs;
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use tokio::sync::Mutex;

use crate::i18n::tr;

const NODE_VERSION: &str = "22.23.5";
const SDK_PACKAGE: &str = include_str!("../cline/package.json");
const SDK_LOCK: &str = include_str!("../cline/package-lock.json");
const WORKER: &str = include_str!("../cline/worker.mjs");
const MAX_NODE_ARCHIVE_BYTES: usize = 100 * 1024 * 1024;
static INSTALL: Mutex<()> = Mutex::const_new(());

struct NodeArchive {
    target: &'static str,
    extension: &'static str,
    sha256: &'static str,
}

impl NodeArchive {
    fn current() -> Option<Self> {
        // Node publishes a separate archive for each application target.
        let (target, extension, sha256) = match (std::env::consts::OS, std::env::consts::ARCH) {
            ("macos", "aarch64") => (
                "darwin-arm64",
                "tar.gz",
                "e7131995759b61a0170b646010d2ad35a5d37b4cb0d471f3e8317eac6f742f3d",
            ),
            ("macos", "x86_64") => (
                "darwin-x64",
                "tar.gz",
                "c53383238206b9ae4db23c5d8a63645e2e753bec8ab51a49cc81939aa64e9422",
            ),
            ("windows", "x86_64") => (
                "win-x64",
                "zip",
                "4a191082e9706866830379d577d2cc8a50c776fcd9436a8d061b063ed0d9a0e3",
            ),
            _ => return None,
        };
        Some(Self {
            target,
            extension,
            sha256,
        })
    }

    fn folder(&self) -> String {
        format!("node-v{NODE_VERSION}-{}", self.target)
    }
}

pub(super) fn node_name() -> &'static str {
    if cfg!(windows) {
        "node.exe"
    } else {
        "node"
    }
}

pub(super) fn background_command(path: impl AsRef<Path>) -> Command {
    let mut command = Command::new(path.as_ref());
    command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .env_remove("NODE_OPTIONS")
        .env_remove("NODE_PATH")
        .kill_on_drop(true);
    #[cfg(windows)]
    command.creation_flags(0x08000000); // CREATE_NO_WINDOW
    command
}

pub(super) async fn ensure_runtime(mut progress: impl FnMut(&str)) -> Result<PathBuf, String> {
    let archive =
        NodeArchive::current().ok_or_else(|| tr("当前平台没有可下载的 Cline SDK 运行环境"))?;
    let mut revision = Sha256::new();
    revision.update(SDK_PACKAGE);
    revision.update(SDK_LOCK);
    revision.update(WORKER);
    let revision = hex_digest(revision);
    let root = crate::paths::config_dir().join("cline");
    let target = root.join(format!("{}-{}", archive.folder(), &revision[..16]));
    if ready(&target) {
        return Ok(target);
    }
    progress("正在准备 Cline SDK…");
    let _install = INSTALL.lock().await;
    if ready(&target) {
        return Ok(target);
    }
    fs::create_dir_all(&root)
        .await
        .map_err(|_| tr("无法创建 Cline SDK 缓存目录"))?;
    let stage = tempfile::Builder::new()
        .prefix(".install-")
        .tempdir_in(&root)
        .map_err(|_| tr("无法创建 Cline SDK 缓存目录"))?;
    let stage = stage.path();
    let filename = format!("{}.{}", archive.folder(), archive.extension);
    let downloaded = stage.join(&filename);
    progress("正在下载 AI 运行环境…");
    download_archive(&archive, &filename, &downloaded).await?;

    let tar = if cfg!(windows) {
        std::env::var_os("SystemRoot")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(r"C:\Windows"))
            .join("System32")
            .join("tar.exe")
    } else {
        PathBuf::from("/usr/bin/tar")
    };
    run_install_command(
        background_command(tar)
            .arg("-xf")
            .arg(&downloaded)
            .arg("-C")
            .arg(stage),
    )
    .await
    .map_err(|_| tr("无法解压 AI 运行环境"))?;
    let runtime = stage.join(archive.folder());
    let (node, npm) = if cfg!(windows) {
        (
            runtime.join("node.exe"),
            runtime.join("node_modules/npm/bin/npm-cli.js"),
        )
    } else {
        (
            runtime.join("bin/node"),
            runtime.join("lib/node_modules/npm/bin/npm-cli.js"),
        )
    };

    fs::write(stage.join("package.json"), SDK_PACKAGE)
        .await
        .map_err(install_error)?;
    fs::write(stage.join("package-lock.json"), SDK_LOCK)
        .await
        .map_err(install_error)?;
    fs::write(stage.join("worker.mjs"), WORKER)
        .await
        .map_err(install_error)?;
    let npm_config = stage.join("npm-user.conf");
    let global_config = stage.join("npm-global.conf");
    fs::write(&npm_config, "").await.map_err(install_error)?;
    fs::write(&global_config, "").await.map_err(install_error)?;
    progress("正在安装 Cline SDK…");
    run_install_command(
        background_command(&node)
            .current_dir(stage)
            .arg(npm)
            .args([
                "ci",
                "--omit=dev",
                "--ignore-scripts",
                "--no-audit",
                "--no-fund",
                "--registry=https://registry.npmjs.org/",
            ])
            .arg("--userconfig")
            .arg(&npm_config)
            .arg("--globalconfig")
            .arg(&global_config)
            .arg("--cache")
            .arg(stage.join("npm-cache")),
    )
    .await
    .map_err(install_error)?;

    fs::rename(node, stage.join(node_name()))
        .await
        .map_err(install_error)?;
    fs::remove_dir_all(runtime).await.map_err(install_error)?;
    fs::remove_file(downloaded).await.map_err(install_error)?;
    fs::remove_dir_all(stage.join("npm-cache"))
        .await
        .map_err(install_error)?;
    fs::write(stage.join(".ready"), "")
        .await
        .map_err(install_error)?;
    if fs::rename(stage, &target).await.is_err() && !ready(&target) {
        return Err(tr("无法启用 Cline SDK"));
    }
    Ok(target)
}

fn ready(directory: &Path) -> bool {
    directory.join(".ready").is_file()
        && directory.join(node_name()).is_file()
        && directory.join("worker.mjs").is_file()
        && directory
            .join("node_modules/@cline/agents/package.json")
            .is_file()
        && directory
            .join("node_modules/@cline/llms/package.json")
            .is_file()
}

fn install_error(_: impl std::fmt::Debug) -> String {
    tr("无法安装 Cline SDK，请检查网络和磁盘空间")
}

async fn run_install_command(command: &mut Command) -> Result<(), ()> {
    let status = tokio::time::timeout(Duration::from_secs(300), command.status())
        .await
        .map_err(|_| ())?
        .map_err(|_| ())?;
    if status.success() {
        Ok(())
    } else {
        Err(())
    }
}

async fn download_archive(
    archive: &NodeArchive,
    filename: &str,
    path: &Path,
) -> Result<(), String> {
    let download_error = |_| tr("下载 AI 运行环境失败，请检查网络");
    let client = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .timeout(Duration::from_secs(300))
        .redirect(reqwest::redirect::Policy::none())
        .build()
        .map_err(download_error)?;
    let url = format!("https://nodejs.org/dist/v{NODE_VERSION}/{filename}");
    let mut response = client
        .get(url)
        .send()
        .await
        .map_err(download_error)?
        .error_for_status()
        .map_err(download_error)?;
    let mut file = fs::File::create(path).await.map_err(install_error)?;
    let mut hash = Sha256::new();
    let mut size = 0;
    while let Some(chunk) = response.chunk().await.map_err(download_error)? {
        size += chunk.len();
        if size > MAX_NODE_ARCHIVE_BYTES {
            return Err(tr("AI 运行环境文件校验失败"));
        }
        hash.update(&chunk);
        file.write_all(&chunk).await.map_err(install_error)?;
    }
    file.flush().await.map_err(install_error)?;
    if hex_digest(hash) != archive.sha256 {
        return Err(tr("AI 运行环境文件校验失败"));
    }
    Ok(())
}

fn hex_digest(hash: Sha256) -> String {
    hash.finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}
