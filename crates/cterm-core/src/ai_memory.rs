//! Durable, explicitly managed AI notes, isolated by a stable project/profile scope.

use std::borrow::Cow;
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json;

const FILE_NAME: &str = "ai-memory.json";
const LOCK_FILE_NAME: &str = "ai-memory.lock";
// Matches ai.rs MAX_REQUEST_BYTES, the existing non-image request body budget.
const MAX_RECALL_BYTES: usize = 1024 * 1024;
static NEXT_ID: AtomicU64 = AtomicU64::new(1);

/// Stable key selects memory; label is presentation only.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Scope {
    pub key: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Entry {
    id: String,
    scope: Scope,
    text: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Store {
    generation: u64,
    entries: Vec<Entry>,
}

impl Default for Store {
    fn default() -> Self {
        Self {
            generation: 0,
            entries: Vec::new(),
        }
    }
}

/// Resolve the durable scope for a conversation.
///
/// A non-empty `profile_id` is the stable profile identity. For transports whose
/// profile has no persisted ID, callers may pass a bridge-computed stable key in
/// that argument. A profile name is never used as identity.
pub fn scope(profile_type: &str, profile_id: &str, profile_name: &str, cwd: &str) -> Scope {
    if profile_type.is_empty() {
        return Scope {
            key: "standalone".into(),
            label: "独立对话".into(),
        };
    }

    if profile_type == "local" {
        // A blank cwd can mean the platform cannot report the running shell's
        // directory. Never substitute the app process cwd, which may point at
        // an unrelated checkout or user directory.
        if cwd.is_empty() {
            let id = if profile_id.is_empty() {
                "unidentified"
            } else {
                profile_id
            };
            return Scope {
                key: format!("local-profile:{id}"),
                label: if profile_name.is_empty() {
                    "本地终端".into()
                } else {
                    profile_name.into()
                },
            };
        }
        let directory = canonical_directory(cwd);
        let root = project_root(&directory);
        let label = root.to_string_lossy().into_owned();
        return Scope {
            key: format!("local:{label}"),
            label,
        };
    }

    // If the bridge cannot provide a stable profile ID, use an explicit
    // unresolved identity rather than leaking the display name into the key.
    let id = if profile_id.is_empty() {
        "unidentified"
    } else {
        profile_id
    };
    Scope {
        key: format!("profile:{profile_type}:{id}"),
        label: if profile_name.is_empty() {
            profile_type.to_owned()
        } else {
            profile_name.to_owned()
        },
    }
}

/// Combine the scopes touched by a multi-terminal turn into an isolated scope.
pub fn group_scope(mut scopes: Vec<Scope>) -> Scope {
    if scopes.is_empty() {
        return scope("", "", "", "");
    }
    scopes.sort_by(|left, right| left.key.cmp(&right.key));
    scopes.dedup_by(|left, right| left.key == right.key);
    let key = combined_scope_key(scopes.iter().map(|scope| scope.key.as_str()));
    if let Some(index) = scopes.iter().position(|scope| scope.key == key) {
        return scopes.swap_remove(index);
    }
    Scope {
        key,
        label: scopes
            .iter()
            .map(|scope| scope.label.as_str())
            .collect::<Vec<_>>()
            .join(" + "),
    }
}

fn combined_scope_key<'a>(keys: impl Iterator<Item = &'a str>) -> String {
    let mut pending: Vec<_> = keys.map(Cow::Borrowed).collect();
    let mut members = Vec::new();
    while let Some(key) = pending.pop() {
        let children = key
            .strip_prefix("group:")
            .and_then(|encoded| serde_json::from_str::<Vec<String>>(encoded).ok());
        match children {
            Some(children) if !children.is_empty() && children.iter().all(|key| !key.is_empty()) => {
                pending.extend(children.into_iter().map(Cow::Owned));
            }
            _ => members.push(key),
        }
    }
    members.sort_unstable();
    members.dedup();
    if members.len() == 1 {
        return members.pop().unwrap().into_owned();
    }
    let encoded = serde_json::to_string(&members).expect("string array serialization cannot fail");
    format!("group:{encoded}")
}

/// Recover the exact set of member scopes from keys written by older versions.
pub(crate) fn normalized_scope_key(key: &str) -> Option<String> {
    if !key.starts_with("group:") {
        return None;
    }
    let normalized = combined_scope_key(std::iter::once(key));
    (normalized != key).then_some(normalized)
}

fn canonical_directory(cwd: &str) -> PathBuf {
    let candidate = if cwd.is_empty() {
        std::env::current_dir().unwrap_or_else(|_| PathBuf::from("/"))
    } else {
        let path = PathBuf::from(cwd);
        if path.is_absolute() {
            path
        } else {
            std::env::current_dir()
                .unwrap_or_else(|_| PathBuf::from("/"))
                .join(path)
        }
    };
    fs::canonicalize(&candidate).unwrap_or_else(|_| lexical_normalize(&candidate))
}

fn lexical_normalize(path: &Path) -> PathBuf {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                if !normalized.pop() && !normalized.has_root() {
                    normalized.push(component.as_os_str());
                }
            }
            other => normalized.push(other.as_os_str()),
        }
    }
    normalized
}

fn project_root(directory: &Path) -> PathBuf {
    for candidate in directory.ancestors() {
        if candidate.join(".git").exists() {
            return candidate.to_path_buf();
        }
    }
    directory.to_path_buf()
}

/// Load the complete store. Missing storage is an empty generation-zero store.
pub fn load() -> Result<String, String> {
    let dir = crate::paths::config_dir();
    with_lock(&dir, || load_from(&dir.join(FILE_NAME)))
        .and_then(|store| serde_json::to_string(&store).map_err(|err| err.to_string()))
}

/// Append notes to a scope if the caller's store generation is still current.
/// Duplicate detection is whitespace-normalized and limited to the same scope.
pub fn append(scope: Scope, notes: Vec<String>, generation: u64) -> Result<(), String> {
    with_lock(&crate::paths::config_dir(), || {
        let path = crate::paths::config_dir().join(FILE_NAME);
        let mut store = load_from(&path)?;
        if append_to(&mut store, scope, notes, generation)? {
            save_to(&path, &store)?;
        }
        Ok(())
    })
}

/// Delete a memory entry by ID. Removing a missing ID is an idempotent no-op.
pub fn delete(id: &str) -> Result<(), String> {
    with_lock(&crate::paths::config_dir(), || {
        let path = crate::paths::config_dir().join(FILE_NAME);
        let mut store = load_from(&path)?;
        if delete_from(&mut store, id)? {
            save_to(&path, &store)?;
        }
        Ok(())
    })
}

/// Return the exact-scope memory block for a request. Notes are selected newest
/// first within the existing non-image request byte budget, then emitted in
/// their original order. The complete store remains available through `load`.
pub fn context(scope: &Scope) -> Result<String, String> {
    let dir = crate::paths::config_dir();
    let store = with_lock(&dir, || load_from(&dir.join(FILE_NAME)))?;
    context_from(&store, scope)
}

fn normalize_text(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn context_from(store: &Store, scope: &Scope) -> Result<String, String> {
    let normalized = normalized_scope_key(&scope.key);
    let key = normalized.as_deref().unwrap_or(&scope.key);
    let matching: Vec<&str> = store
        .entries
        .iter()
        .filter(|entry| entry.scope.key == key)
        .map(|entry| entry.text.as_str())
        .collect();
    if matching.is_empty() {
        return Ok(String::new());
    }
    let mut selected = Vec::new();
    let mut selected_bytes: usize = 2; // JSON array brackets.
    for note in matching.into_iter().rev() {
        let encoded_note = serde_json::to_string(note).map_err(|err| err.to_string())?;
        let separator_bytes = usize::from(!selected.is_empty());
        let next_bytes = selected_bytes
            .saturating_add(separator_bytes)
            .saturating_add(encoded_note.len());
        if next_bytes > MAX_RECALL_BYTES {
            // One oversized note must not block recall of other notes that fit.
            continue;
        }
        selected_bytes = next_bytes;
        selected.push(note);
    }
    if selected.is_empty() {
        return Ok(String::new());
    }
    selected.reverse();
    serde_json::to_string(&selected).map_err(|err| err.to_string())
}

fn append_to(
    store: &mut Store,
    mut scope: Scope,
    notes: Vec<String>,
    generation: u64,
) -> Result<bool, String> {
    if store.generation != generation {
        // A deletion may have removed a note the in-flight request would reintroduce.
        return Ok(false);
    }
    if let Some(key) = normalized_scope_key(&scope.key) {
        scope.key = key;
    }
    let mut known: std::collections::HashSet<String> = store
        .entries
        .iter()
        .filter(|entry| entry.scope.key == scope.key)
        .map(|entry| normalize_text(&entry.text))
        .collect();
    let mut changed = false;
    for text in notes {
        let normalized = normalize_text(&text);
        if normalized.is_empty() || !known.insert(normalized) {
            continue;
        }
        let id = next_id(store);
        store.entries.push(Entry {
            id,
            scope: scope.clone(),
            text: text.trim().to_owned(),
        });
        changed = true;
    }
    Ok(changed)
}

fn delete_from(store: &mut Store, id: &str) -> Result<bool, String> {
    let previous_len = store.entries.len();
    store.entries.retain(|entry| entry.id != id);
    if store.entries.len() == previous_len {
        return Ok(false);
    }
    store.generation = store
        .generation
        .checked_add(1)
        .ok_or_else(|| "AI memory generation overflow".to_string())?;
    Ok(true)
}

fn next_id(store: &Store) -> String {
    loop {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let sequence = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let id = format!("memory-{nanos}-{}-{sequence}", std::process::id());
        if store.entries.iter().all(|entry| entry.id != id) {
            return id;
        }
    }
}

fn with_lock<T>(dir: &Path, action: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    fs::create_dir_all(dir).map_err(|err| format!("创建 AI memory 目录失败：{err}"))?;
    let lock_path = dir.join(LOCK_FILE_NAME);
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(lock_path)
        .map_err(|err| format!("打开 AI memory 锁失败：{err}"))?;
    lock.lock()
        .map_err(|err| format!("锁定 AI memory 失败：{err}"))?;
    action()
}

fn load_from(path: &Path) -> Result<Store, String> {
    let json = match fs::read_to_string(path) {
        Ok(json) => json,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Store::default()),
        Err(err) => return Err(format!("读取 AI memory 失败：{err}")),
    };
    let mut store: Store =
        serde_json::from_str(&json).map_err(|err| format!("AI memory JSON 格式错误：{err}"))?;
    validate_store(&store)?;
    let mut replacements = HashMap::<String, String>::new();
    for entry in &mut store.entries {
        if let Some(replacement) = replacements.get(&entry.scope.key) {
            entry.scope.key = replacement.clone();
        } else if let Some(key) = normalized_scope_key(&entry.scope.key) {
            replacements.insert(std::mem::replace(&mut entry.scope.key, key.clone()), key);
        }
    }
    if !replacements.is_empty() {
        // Under the store lock, persist the repair when possible. A failed
        // rewrite leaves the old file intact and should not hide valid notes.
        let _ = save_to(path, &store);
    }
    Ok(store)
}

fn validate_store(store: &Store) -> Result<(), String> {
    let mut ids = std::collections::HashSet::with_capacity(store.entries.len());
    for entry in &store.entries {
        if entry.id.is_empty() || !ids.insert(entry.id.as_str()) {
            return Err("AI memory entry id 无效或重复".into());
        }
        if entry.scope.key.is_empty() {
            return Err("AI memory scope key 不能为空".into());
        }
        if entry.text.trim().is_empty() {
            return Err("AI memory entry 不能为空".into());
        }
    }
    Ok(())
}

fn save_to(path: &Path, store: &Store) -> Result<(), String> {
    validate_store(store)?;
    let dir = path
        .parent()
        .ok_or_else(|| "AI memory 文件路径无父目录".to_string())?;
    fs::create_dir_all(dir).map_err(|err| format!("创建 AI memory 目录失败：{err}"))?;
    let mut temp = tempfile::NamedTempFile::new_in(dir)
        .map_err(|err| format!("创建 AI memory 临时文件失败：{err}"))?;
    let json = serde_json::to_vec(store).map_err(|err| err.to_string())?;
    temp.write_all(&json)
        .map_err(|err| format!("写入 AI memory 失败：{err}"))?;
    temp.as_file()
        .sync_all()
        .map_err(|err| format!("刷新 AI memory 临时文件失败：{err}"))?;
    temp.persist(path)
        .map_err(|err| format!("原子保存 AI memory 失败：{}", err.error))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Barrier};
    use std::thread;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "cterm-ai-memory-{name}-{}-{}",
            std::process::id(),
            NEXT_ID.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn test_scope(key: &str, label: &str) -> Scope {
        Scope {
            key: key.into(),
            label: label.into(),
        }
    }

    #[test]
    fn scope_uses_project_root_and_stable_transport_identity() {
        let dir = temp_dir("scope");
        let project = dir.join("repo");
        fs::create_dir_all(project.join(".git")).unwrap();
        let nested = project.join("src/nested");
        fs::create_dir_all(&nested).unwrap();
        let first = scope("local", "p1", "Shell", nested.to_str().unwrap());
        let second = scope("local", "p2", "Other name", project.to_str().unwrap());
        assert_eq!(first.key, second.key);
        assert_eq!(
            first.label,
            project.canonicalize().unwrap().to_string_lossy()
        );

        let ssh_a = scope("ssh", "profile-1", "Prod", "/remote/a");
        let ssh_b = scope("ssh", "profile-1", "Renamed", "/remote/b");
        let ssh_other = scope("ssh", "profile-2", "Prod", "/remote/a");
        assert_eq!(ssh_a.key, ssh_b.key);
        assert_ne!(ssh_a.key, ssh_other.key);
        assert_eq!(ssh_a.label, "Prod");
        assert_eq!(scope("", "", "", "").key, "standalone");
        let no_cwd = scope("local", "profile-local", "Default Shell", "");
        assert_eq!(no_cwd.key, "local-profile:profile-local");
        assert_eq!(no_cwd.label, "Default Shell");
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn group_scope_is_order_independent_and_isolated() {
        let a = test_scope("a", "A");
        let b = test_scope("b", "B");
        assert_eq!(group_scope(vec![a.clone()]), a);
        assert_eq!(group_scope(vec![]).key, "standalone");
        let first = group_scope(vec![b.clone(), a.clone(), a.clone()]);
        let second = group_scope(vec![a.clone(), b.clone()]);
        assert_eq!(first, second);
        assert_ne!(first.key, a.key);
        assert_ne!(first.key, b.key);
        assert!(first.key.starts_with("group:["));
    }

    #[test]
    fn regrouping_existing_scope_is_stable_and_only_adds_new_members() {
        let a = test_scope("local:a", "A");
        let b = test_scope("profile:ssh:b", "B");
        let c = test_scope("profile:ssh:c", "C");
        let group = group_scope(vec![a.clone(), b.clone()]);
        for _ in 0..5 {
            assert_eq!(group_scope(vec![group.clone(), b.clone()]), group);
        }
        assert_eq!(
            group_scope(vec![group, b.clone(), c.clone()]).key,
            group_scope(vec![a, b, c]).key
        );
    }

    #[test]
    fn loading_legacy_notes_repairs_nested_keys_without_changing_notes() {
        let dir = temp_dir("legacy-keys");
        let path = dir.join(FILE_NAME);
        let a = test_scope("local:a", "A");
        let b = test_scope("profile:ssh:b", "B");
        let group = group_scope(vec![a.clone(), b.clone()]);
        let nested = format!(
            "group:{}",
            serde_json::json!([group.key, b.key, group.key])
        );
        let store = Store {
            generation: 7,
            entries: vec![
                Entry {
                    id: "other".into(),
                    scope: a.clone(),
                    text: "one terminal only".into(),
                },
                Entry {
                    id: "legacy".into(),
                    scope: test_scope(&nested, "Original label"),
                    text: "group note".into(),
                },
            ],
        };
        save_to(&path, &store).unwrap();

        let loaded = load_from(&path).unwrap();
        assert_eq!(loaded.generation, 7);
        assert_eq!(loaded.entries[1].id, "legacy");
        assert_eq!(loaded.entries[1].scope.label, "Original label");
        assert_eq!(context_from(&loaded, &group).unwrap(), r#"["group note"]"#);
        assert_eq!(context_from(&loaded, &a).unwrap(), r#"["one terminal only"]"#);
        let persisted: Store = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        assert_eq!(persisted.entries[1].scope.key, group.key);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn append_round_trips_deduplicates_only_within_scope_and_deletes_idempotently() {
        let dir = temp_dir("roundtrip");
        let path = dir.join(FILE_NAME);
        let alpha = test_scope("project:a", "A");
        let beta = test_scope("project:b", "B");
        let mut store = Store::default();
        store.entries.push(Entry {
            id: "existing".into(),
            scope: alpha.clone(),
            text: "remember   this".into(),
        });
        save_to(&path, &store).unwrap();

        assert!(append_to(
            &mut store,
            alpha.clone(),
            vec![" remember this ".into(), "new\nitem".into()],
            0,
        )
        .unwrap());
        save_to(&path, &store).unwrap();
        let mut store = load_from(&path).unwrap();
        assert_eq!(store.generation, 0);
        assert_eq!(store.entries.len(), 2);
        assert_eq!(store.entries[1].text, "new\nitem");

        assert!(append_to(&mut store, beta.clone(), vec!["remember this".into()], 0).unwrap());
        assert_eq!(store.entries.len(), 3);

        let before_delete_generation = store.generation;
        let target_id = store.entries[0].id.clone();
        assert!(delete_from(&mut store, &target_id).unwrap());
        assert_eq!(store.generation, before_delete_generation + 1);
        assert!(!append_to(&mut store, alpha, vec!["remember this".into()], 0).unwrap());
        assert!(!delete_from(&mut store, &target_id).unwrap());
        assert_eq!(store.generation, before_delete_generation + 1);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn locked_concurrent_updates_combine_without_lost_writes() {
        let dir = Arc::new(temp_dir("concurrent"));
        let path = dir.join(FILE_NAME);
        save_to(&path, &Store::default()).unwrap();
        let barrier = Arc::new(Barrier::new(3));
        let mut threads = Vec::new();
        for note in ["one", "two"] {
            let dir = dir.clone();
            let barrier = barrier.clone();
            threads.push(thread::spawn(move || {
                barrier.wait();
                with_lock(&dir, || {
                    let mut store = load_from(&dir.join(FILE_NAME))?;
                    append_to(&mut store, test_scope("same", "same"), vec![note.into()], 0)?;
                    save_to(&dir.join(FILE_NAME), &store)
                })
                .unwrap();
            }));
        }
        barrier.wait();
        for worker in threads {
            worker.join().unwrap();
        }
        let store = load_from(&path).unwrap();
        assert_eq!(store.entries.len(), 2);
        assert_eq!(store.generation, 0);
        fs::remove_dir_all(&*dir).unwrap();
    }

    #[test]
    fn deleting_a_stale_scope_id_never_removes_another_entry() {
        let first = Entry {
            id: "a".into(),
            scope: test_scope("scope:a", "A"),
            text: "one".into(),
        };
        let second = Entry {
            id: "b".into(),
            scope: test_scope("scope:b", "B"),
            text: "two".into(),
        };
        let mut store = Store {
            generation: 3,
            entries: vec![first, second],
        };
        assert!(!delete_from(&mut store, "missing").unwrap());
        assert_eq!(store.generation, 3);
        assert_eq!(store.entries.len(), 2);
        assert!(delete_from(&mut store, "a").unwrap());
        assert_eq!(store.generation, 4);
        assert_eq!(store.entries.len(), 1);
        assert_eq!(store.entries[0].id, "b");
    }

    #[test]
    fn recall_is_exact_scope_newest_first_under_budget_and_reflects_deletion() {
        let scope = test_scope("project:a", "A");
        let other = test_scope("project:b", "B");
        let mut store = Store::default();
        store.entries = vec![
            Entry {
                id: "old".into(),
                scope: scope.clone(),
                text: "old note".into(),
            },
            Entry {
                id: "other".into(),
                scope: other,
                text: "other project".into(),
            },
            Entry {
                id: "oversized".into(),
                scope: scope.clone(),
                text: "y".repeat(MAX_RECALL_BYTES),
            },
            Entry {
                id: "new".into(),
                scope: scope.clone(),
                text: "new note".into(),
            },
        ];
        assert_eq!(
            context_from(&store, &scope).unwrap(),
            r#"["old note","new note"]"#
        );
        assert_eq!(
            context_from(&store, &test_scope("missing", "M")).unwrap(),
            ""
        );

        store.entries[0].text = "x".repeat(MAX_RECALL_BYTES);
        let selected: Vec<String> =
            serde_json::from_str(&context_from(&store, &scope).unwrap()).unwrap();
        assert_eq!(selected, vec!["new note"]);

        let generation = store.generation;
        assert!(delete_from(&mut store, "new").unwrap());
        assert!(!append_to(
            &mut store,
            scope.clone(),
            vec!["should be stale".into()],
            generation
        )
        .unwrap());
        assert_eq!(context_from(&store, &scope).unwrap(), "");
    }
}
