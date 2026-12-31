//! SFTP：在已认证的 SSH 连接上开 sftp 子系统，供界面的文件面板使用。
//! 所有方法都是阻塞的（内部在共享的 tokio 运行时上执行），由桥接层在工作线程调用。

use std::path::Path;
use std::sync::{LazyLock, Mutex};
use std::time::UNIX_EPOCH;

use alacritty_terminal::vte::Perform;
use regex::Regex;
use russh_sftp::client::SftpSession;
use russh_sftp::protocol::OpenFlags;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::i18n::tr;
use crate::ssh::{SshShared, RUNTIME};

#[derive(Debug, Clone, PartialEq)]
pub struct SftpEntry {
    pub name: String,
    pub is_dir: bool,
    pub is_link: bool,
    pub size: u64,
    /// Unix 秒，未知时为 0
    pub modified: i64,
    /// 权限位（如 0o755），未知时为 0
    pub permissions: u32,
}

pub struct Sftp {
    session: SftpSession,
}

#[derive(Default)]
pub(crate) struct DirectoryReports {
    osc7: Option<String>,
    title: Option<String>,
}

impl DirectoryReports {
    pub(crate) fn directory(&self) -> Option<String> {
        self.osc7.clone().or_else(|| self.title.clone())
    }
}

pub(crate) struct DirectoryObserver<'a>(pub &'a Mutex<DirectoryReports>);

impl Perform for DirectoryObserver<'_> {
    fn osc_dispatch(&mut self, params: &[&[u8]], _bell_terminated: bool) {
        match params {
            [b"7", uri @ ..] => {
                if let Some(path) = directory_uri(&uri.join(&b';')) {
                    self.0.lock().unwrap().osc7 = Some(path);
                }
            }
            [b"0" | b"2", title @ ..] if !title.is_empty() => {
                let title = title.join(&b';');
                if let Ok(title) = std::str::from_utf8(&title) {
                    if let Some(path) = shell_directory(title) {
                        self.0.lock().unwrap().title = Some(path.to_owned());
                    }
                }
            }
            _ => {}
        }
    }
}

fn directory_uri(uri: &[u8]) -> Option<String> {
    let uri = uri.strip_prefix(b"file://")?;
    let mut path = &uri[uri.iter().position(|&byte| byte == b'/')?..];
    let mut decoded = Vec::with_capacity(path.len());
    while let Some((&byte, rest)) = path.split_first() {
        if byte == b'%' {
            let hex = std::str::from_utf8(rest.get(..2)?).ok()?;
            if !hex.bytes().all(|byte| byte.is_ascii_hexdigit()) {
                return None;
            }
            decoded.push(u8::from_str_radix(hex, 16).ok()?);
            path = &rest[2..];
        } else {
            if matches!(byte, b'?' | b'#') {
                return None;
            }
            decoded.push(byte);
            path = rest;
        }
    }
    let decoded = String::from_utf8(decoded).ok()?;
    (!decoded.contains('\0')).then_some(decoded)
}

/// 兼容将绝对路径或 ~ 写入 user@host: 提示符／标题的 Shell。
fn shell_directory(text: &str) -> Option<&str> {
    static PREFIX: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"^(?:\([^\r\n()]+\)\s*)*[\w.-]+@[\w.-]+: ?").unwrap()
    });
    let path = &text[PREFIX.find(text)?.end()..];
    (path.starts_with('/') || path == "~" || path.starts_with("~/")).then_some(path)
}

pub(crate) fn prompt_directory(prompt: &str) -> Option<String> {
    let prompt = prompt.trim_end().strip_suffix(['$', '#', '%', '>'])?;
    shell_directory(prompt).map(str::to_owned)
}

fn fail(action: &str, err: impl std::fmt::Display + Sync) -> String {
    crate::log::warn(&format!("SFTP {action}失败：{err}"));
    trf!("{action}失败：{err}", action = tr(action), err = err)
}

/// 远端路径拼接（SFTP 路径总是 / 分隔，与本机系统无关）
pub fn join(dir: &str, name: &str) -> String {
    if dir.ends_with('/') {
        return format!("{dir}{name}");
    }
    format!("{dir}/{name}")
}

pub fn parent(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    match trimmed.rfind('/') {
        Some(0) | None => "/".into(),
        Some(index) => trimmed[..index].into(),
    }
}

const CHUNK: usize = 256 * 1024;

impl Sftp {
    pub fn open(shared: &SshShared) -> Result<Sftp, String> {
        RUNTIME.block_on(async {
            let stream = shared.open_subsystem("sftp").await?;
            let session = SftpSession::new(stream)
                .await
                .map_err(|err| fail("启动 SFTP", err))?;
            Ok(Sftp { session })
        })
    }

    pub fn home(&self) -> Result<String, String> {
        RUNTIME
            .block_on(self.session.canonicalize("."))
            .map_err(|err| fail("读取主目录", err))
    }

    /// 终端路径可能位于 SFTP 根目录之外，无法访问时使用 SFTP 主目录。
    pub fn initial_directory(&self, reported: Option<String>) -> Result<String, String> {
        let Some(reported) = reported else {
            return self.home();
        };
        let path = if let Some(relative) = reported.strip_prefix("~/") {
            join(&self.home()?, relative)
        } else if reported.starts_with('/') {
            reported
        } else {
            return self.home();
        };
        if RUNTIME
            .block_on(self.session.metadata(&path))
            .is_ok_and(|metadata| metadata.is_dir())
        {
            Ok(path)
        } else {
            self.home()
        }
    }

    /// 目录在前、按名称排序；不含 . 和 ..
    pub fn list(&self, path: &str) -> Result<Vec<SftpEntry>, String> {
        let entries = RUNTIME
            .block_on(self.session.read_dir(path))
            .map_err(|err| fail("读取目录", err))?;
        let mut result = Vec::new();
        for entry in entries {
            let name = entry.file_name();
            if name == "." || name == ".." {
                continue;
            }
            let metadata = entry.metadata();
            let file_type = entry.file_type();
            let modified = metadata
                .modified()
                .ok()
                .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
                .map(|duration| duration.as_secs() as i64)
                .unwrap_or(0);
            result.push(SftpEntry {
                name,
                is_dir: file_type.is_dir(),
                is_link: file_type.is_symlink(),
                size: metadata.len(),
                modified,
                permissions: metadata.permissions.unwrap_or(0) & 0o7777,
            });
        }
        result.sort_by(|a, b| {
            b.is_dir
                .cmp(&a.is_dir)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        Ok(result)
    }

    pub fn mkdir(&self, path: &str) -> Result<(), String> {
        RUNTIME
            .block_on(self.session.create_dir(path))
            .map_err(|err| fail("新建文件夹", err))
    }

    pub fn rename(&self, from: &str, to: &str) -> Result<(), String> {
        RUNTIME
            .block_on(self.session.rename(from, to))
            .map_err(|err| fail("重命名", err))
    }

    /// 删除文件或整个目录（递归）
    pub fn remove(&self, path: &str, is_dir: bool) -> Result<(), String> {
        if !is_dir {
            return RUNTIME
                .block_on(self.session.remove_file(path))
                .map_err(|err| fail("删除", err));
        }
        for entry in self.list(path)? {
            let child = join(path, &entry.name);
            // 符号链接当文件删，不跟进去
            self.remove(&child, entry.is_dir && !entry.is_link)?;
        }
        RUNTIME
            .block_on(self.session.remove_dir(path))
            .map_err(|err| fail("删除", err))
    }

    /// 下载单个文件；progress(已完成, 总大小)
    pub fn download(
        &self,
        remote: &str,
        local: &Path,
        progress: &dyn Fn(u64, u64),
    ) -> Result<(), String> {
        RUNTIME.block_on(async {
            let total = self
                .session
                .metadata(remote)
                .await
                .map(|metadata| metadata.len())
                .unwrap_or(0);
            let mut source = self
                .session
                .open(remote)
                .await
                .map_err(|err| fail("打开远端文件", err))?;
            // 先写临时文件，完成后改名，避免中断时留下看似完整的半截文件
            let partial = std::path::PathBuf::from(format!("{}.part", local.display()));
            let mut target = tokio::fs::File::create(&partial)
                .await
                .map_err(|err| fail("创建本地文件", err))?;
            let mut buffer = vec![0u8; CHUNK];
            let mut done = 0u64;
            loop {
                let count = source
                    .read(&mut buffer)
                    .await
                    .map_err(|err| fail("下载", err))?;
                if count == 0 {
                    break;
                }
                target
                    .write_all(&buffer[..count])
                    .await
                    .map_err(|err| fail("写入本地文件", err))?;
                done += count as u64;
                progress(done, total);
            }
            target
                .flush()
                .await
                .map_err(|err| fail("写入本地文件", err))?;
            drop(target);
            tokio::fs::rename(&partial, local)
                .await
                .map_err(|err| fail("保存文件", err))?;
            Ok(())
        })
    }

    /// 上传文件或目录（目录递归）；progress(已完成字节, 总字节)
    pub fn upload(
        &self,
        local: &Path,
        remote: &str,
        progress: &dyn Fn(u64, u64),
    ) -> Result<(), String> {
        let total = local_size(local);
        let mut done = 0u64;
        self.upload_inner(local, remote, &mut done, total, progress)
    }

    fn upload_inner(
        &self,
        local: &Path,
        remote: &str,
        done: &mut u64,
        total: u64,
        progress: &dyn Fn(u64, u64),
    ) -> Result<(), String> {
        if local.is_dir() {
            let exists = RUNTIME
                .block_on(self.session.try_exists(remote))
                .unwrap_or(false);
            if !exists {
                self.mkdir(remote)?;
            }
            let entries = std::fs::read_dir(local).map_err(|err| fail("读取本地目录", err))?;
            for entry in entries.flatten() {
                if is_linked_dir(&entry) {
                    continue;
                }
                let name = entry.file_name().to_string_lossy().into_owned();
                self.upload_inner(&entry.path(), &join(remote, &name), done, total, progress)?;
            }
            return Ok(());
        }
        RUNTIME.block_on(async {
            let mut source = tokio::fs::File::open(local)
                .await
                .map_err(|err| fail("打开本地文件", err))?;
            let flags = OpenFlags::CREATE | OpenFlags::TRUNCATE | OpenFlags::WRITE;
            let mut target = self
                .session
                .open_with_flags(remote, flags)
                .await
                .map_err(|err| fail("创建远端文件", err))?;
            let mut buffer = vec![0u8; CHUNK];
            loop {
                let count = source
                    .read(&mut buffer)
                    .await
                    .map_err(|err| fail("读取本地文件", err))?;
                if count == 0 {
                    break;
                }
                target
                    .write_all(&buffer[..count])
                    .await
                    .map_err(|err| fail("上传", err))?;
                *done += count as u64;
                progress(*done, total);
            }
            target.shutdown().await.map_err(|err| fail("上传", err))?;
            Ok(())
        })
    }

    pub fn close(&self) {
        let _ = RUNTIME.block_on(self.session.close());
    }
}

fn local_size(path: &Path) -> u64 {
    if path.is_dir() {
        let Ok(entries) = std::fs::read_dir(path) else {
            return 0;
        };
        let mut total = 0;
        for entry in entries.flatten() {
            if !is_linked_dir(&entry) {
                total += local_size(&entry.path());
            }
        }
        return total;
    }
    path.metadata().map(|metadata| metadata.len()).unwrap_or(0)
}

/// 目录里指向目录的符号链接不跟进：链接回上级会无限递归。拖进来的顶层项是链接时照常跟进
fn is_linked_dir(entry: &std::fs::DirEntry) -> bool {
    entry
        .file_type()
        .map(|file_type| file_type.is_symlink())
        .unwrap_or(false)
        && entry.path().is_dir()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_track_encoded_paths_and_standard_shell_titles() {
        let directory = Mutex::new(DirectoryReports::default());
        let mut observer = DirectoryObserver(&directory);
        let mut parser = alacritty_terminal::vte::Parser::new();
        parser.advance(&mut observer, b"\x1b]0;(chroot) tester@example.com: ~/log\x07");
        assert_eq!(directory.lock().unwrap().directory().as_deref(), Some("~/log"));
        parser.advance(&mut observer, b"\x1b]7;file://example.com/srv/a%20");
        parser.advance(&mut observer, b"b%23%E4%B8%AD;c\x1b\\");
        assert_eq!(directory.lock().unwrap().directory().as_deref(), Some("/srv/a b#中;c"));
        parser.advance(&mut observer, b"\x1b]7;file:///bad%00path\x07\x1b]2;editor\x07");
        assert_eq!(directory.lock().unwrap().directory().as_deref(), Some("/srv/a b#中;c"));
        assert_eq!(prompt_directory("tester@example.com:/srv/a b$ ").as_deref(), Some("/srv/a b"));
        assert_eq!(prompt_directory("tester@example.com:/srv/a b$ pwd"), None);
    }

    #[test]
    fn remote_paths() {
        assert_eq!(join("/home/me", "a.txt"), "/home/me/a.txt");
        assert_eq!(join("/", "etc"), "/etc");
        assert_eq!(parent("/home/me/a.txt"), "/home/me");
        assert_eq!(parent("/home"), "/");
        assert_eq!(parent("/"), "/");
        assert_eq!(parent("/home/me/"), "/home");
    }

    #[test]
    fn remote_path_edge_cases() {
        assert_eq!(join("/home/me/", "a b.txt"), "/home/me/a b.txt");
        assert_eq!(join("relative", "x"), "relative/x");
        assert_eq!(parent("relative/x"), "relative");
        assert_eq!(parent("x"), "/");
        assert_eq!(parent(""), "/");
        assert_eq!(parent("//"), "/");
    }

    #[cfg(unix)]
    #[test]
    fn upload_total_skips_linked_directories() {
        let dir = std::env::temp_dir().join(format!("cterm-sftp-loop-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("sub")).unwrap();
        std::fs::write(dir.join("sub/a.txt"), b"12345").unwrap();
        // 指回上级的链接：跟进就会无限递归
        std::os::unix::fs::symlink(&dir, dir.join("sub/loop")).unwrap();
        assert_eq!(local_size(&dir), 5);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn upload_total_counts_nested_files() {
        let dir = std::env::temp_dir().join(format!("cterm-sftp-size-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("sub/deeper")).unwrap();
        std::fs::write(dir.join("a.txt"), b"12345").unwrap();
        std::fs::write(dir.join("sub/b.bin"), [0u8; 100]).unwrap();
        std::fs::write(dir.join("sub/deeper/c"), b"xy").unwrap();
        assert_eq!(local_size(&dir), 107);
        assert_eq!(local_size(&dir.join("a.txt")), 5);
        assert_eq!(local_size(&dir.join("missing")), 0);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
