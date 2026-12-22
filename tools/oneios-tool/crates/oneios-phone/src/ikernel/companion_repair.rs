//! One-time, layout-only repair for an installed OneiOS companion.
//! Unlike sync-v54, never replaces the app or touches unrelated guest state.

use super::{pin_bundle_in_icon_state, refuse_running, Adb, ONEIOS_APP_BUNDLE_ID};
use anyhow::{bail, ensure, Context, Result};
use oneios_fwprep::plistx::unmarshal;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

const ROOT: &str = "/data/local/tmp/oneios/ikernel-root";
const LAYOUTS: [&str; 2] = ["IconState.plist", "DesiredIconState.plist"];
const SPRINGBOARD: &str = "private/var/mobile/Library/SpringBoard";
const INTERNAL_DAEMON: &str = "private/var/mobile/Containers/Data/InternalDaemon";
const BUILD: &str = "System/Library/CoreServices/SystemVersion.plist";
const TREE: &str = "System/Library/Caches/idroid/DeviceTree";

struct RemoteCleanup<'a> {
    adb: &'a Adb,
    path: String,
}

impl Drop for RemoteCleanup<'_> {
    fn drop(&mut self) {
        let _ = self.adb.root(&format!("rm -rf '{}'", self.path));
    }
}

fn contains_bundle(bytes: &[u8]) -> Result<bool> {
    let state = unmarshal(bytes).map_err(|e| anyhow::anyhow!("invalid SpringBoard layout: {e}"))?;
    let root = state.as_dictionary().context("SpringBoard layout root must be a dictionary")?;
    let mut placed = false;
    let mut pages = 0usize;
    if let Some(dock) = root.get("buttonBar") {
        dock.as_array().context("SpringBoard buttonBar must be an array")?;
    }
    if let Some(icon_lists) = root.get("iconLists") {
        let icon_lists = icon_lists.as_array().context("SpringBoard iconLists must be an array")?;
        ensure!(icon_lists.iter().all(|page| page.as_array().is_some()), "SpringBoard layout contains an invalid page");
        pages = icon_lists.len();
    }
    let mut stack: Vec<_> = [root.get("buttonBar"), root.get("iconLists")].into_iter().flatten().collect();
    while let Some(node) = stack.pop() {
        if node.as_string() == Some(ONEIOS_APP_BUNDLE_ID) {
            placed = true;
        } else if let Some(arr) = node.as_array() {
            stack.extend(arr);
        } else if let Some(dict) = node.as_dictionary() {
            if let Some(dock) = dict.get("buttonBar") {
                dock.as_array().context("nested SpringBoard buttonBar must be an array")?;
            }
            if let Some(icon_lists) = dict.get("iconLists") {
                let icon_lists = icon_lists.as_array().context("nested SpringBoard iconLists must be an array")?;
                ensure!(
                    icon_lists.iter().all(|page| page.as_array().is_some()),
                    "SpringBoard folder contains an invalid page"
                );
            }
            stack.extend([dict.get("buttonBar"), dict.get("iconLists")].into_iter().flatten());
        }
    }
    ensure!(placed || pages > 0, "SpringBoard layout has no saved Home Screen pages");
    Ok(placed)
}

fn local_temp() -> Result<(PathBuf, oneios_common::job::Temp)> {
    let nonce = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
    let dir = std::env::temp_dir().join(format!("oneios-companion-repair-{}-{nonce:x}", std::process::id()));
    fs::create_dir(&dir)?;
    let guard = oneios_common::job::temp(&dir);
    Ok((dir, guard))
}

fn sha(path: &Path) -> Result<String> {
    Ok(oneios_common::sha256_file(path)?.1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use oneios_fwprep::plistx::{dict, marshal_binary, strs};

    #[test]
    fn placement_repair_preserves_existing_and_rejects_unsaved_or_invalid_layouts() {
        let existing = marshal_binary(&dict([("iconLists", {
            let mut pages = strs(&[]);
            pages.as_array_mut().unwrap().push(strs(&["com.apple.Preferences", ONEIOS_APP_BUNDLE_ID]));
            pages
        })]))
        .unwrap();
        assert!(contains_bundle(&existing).unwrap());
        assert_eq!(pin_bundle_in_icon_state(&existing, ONEIOS_APP_BUNDLE_ID).unwrap(), existing);

        let empty = marshal_binary(&dict([("iconLists", strs(&[]))])).unwrap();
        assert!(contains_bundle(&empty).is_err());
        assert!(pin_bundle_in_icon_state(&empty, ONEIOS_APP_BUNDLE_ID).unwrap() == empty);
        assert!(contains_bundle(b"not a plist").is_err());
        assert!(pin_bundle_in_icon_state(b"not a plist", ONEIOS_APP_BUNDLE_ID).is_err());
    }

    #[test]
    fn placement_repair_appends_without_moving_existing_items() {
        let mut pages = strs(&[]);
        pages.as_array_mut().unwrap().push(strs(&["com.apple.Preferences", "com.apple.Safari"]));
        let original = marshal_binary(&dict([("iconLists", pages)])).unwrap();
        assert!(!contains_bundle(&original).unwrap());
        let updated = pin_bundle_in_icon_state(&original, ONEIOS_APP_BUNDLE_ID).unwrap();
        let value = unmarshal(&updated).unwrap();
        let pages = value.as_dictionary().unwrap()["iconLists"].as_array().unwrap();
        assert_eq!(pages[0], strs(&["com.apple.Preferences", "com.apple.Safari"]));
        assert_eq!(pages[1], strs(&[ONEIOS_APP_BUNDLE_ID]));
    }
}

pub(super) fn run(adb: &Adb) -> Result<()> {
    adb.refuse_in_session()?;
    refuse_running(adb)?;
    let nonce = SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos();
    let remote = format!("/data/local/tmp/oneios/companion-repair-{nonce:x}");
    let _remote_cleanup = RemoteCleanup { adb, path: remote.clone() };
    let setup = adb.shell(&format!("umask 077; mkdir '{}'", remote))?;
    ensure!(setup.ok(), "creating private companion repair staging directory failed");
    let root = format!("{ROOT}");
    let preflight = format!(
        r#"set -eu
R='{root}'
P='{remote}'
[ -d "$R" ] && [ ! -L "$R" ] && [ "$(realpath "$R")" = "$R" ] || {{ echo '@@REFUSED missing or unsafe V54 root'; exit 3; }}
[ -d "$R/Applications" ] && [ ! -L "$R/Applications" ] && [ "$(realpath "$R/Applications")" = "$R/Applications" ] && [ -d "$R/Applications/OneiOS.app" ] && [ ! -L "$R/Applications/OneiOS.app" ] && [ -f "$R/Applications/OneiOS.app/OneiOS" ] && [ ! -L "$R/Applications/OneiOS.app/OneiOS" ] || {{ echo '@@REFUSED installed OneiOS.app is missing or unsafe'; exit 3; }}
[ -f "$R/{build}" ] && [ ! -L "$R/{build}" ] && [ "$(realpath "$R/{build}")" = "$R/{build}" ] && [ -f "$R/{tree}" ] && [ ! -L "$R/{tree}" ] && [ "$(realpath "$R/{tree}")" = "$R/{tree}" ] || {{ echo '@@REFUSED V54 identity files missing or unsafe'; exit 3; }}
[ -d "$P" ] && [ ! -L "$P" ] && [ "$(realpath "$P")" = "$P" ] || {{ echo '@@REFUSED unsafe repair staging directory'; exit 3; }}
cp "$R/{build}" "$P/SystemVersion.plist"
cp "$R/{tree}" "$P/DeviceTree"
chmod 0644 "$P/SystemVersion.plist" "$P/DeviceTree"
SD="$R/{springboard}"
[ -d "$SD" ] && [ ! -L "$SD" ] && [ "$(realpath "$SD")" = "$SD" ] || {{ echo '@@REFUSED unsafe SpringBoard layout directory'; exit 3; }}
for n in IconState.plist DesiredIconState.plist; do
  f="$R/{springboard}/$n"
  if [ -e "$f" ] || [ -L "$f" ]; then
    [ -f "$f" ] && [ ! -L "$f" ] || {{ echo "@@REFUSED unsafe $n"; exit 3; }}
    cp "$f" "$P/$n"
    chmod 0644 "$P/$n"
    echo "@@LAYOUT $n $(sha256sum "$f" | cut -d' ' -f1)"
  fi
done
ID="$R/{internal_daemon}"
if [ -d "$ID" ] && [ ! -L "$ID" ] && [ "$(realpath "$ID")" = "$ID" ]; then
  for d in "$ID"/*; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    dn=${{d##*/}}
    case "$dn" in *[!A-Za-z0-9._-]*) echo '@@REFUSED unexpected InternalDaemon child'; exit 3;; esac
    C="$d/Library/Caches"
    [ -d "$C" ] && [ ! -L "$C" ] && [ "$(realpath "$C")" = "$C" ] || continue
    for f in "$C"/*LaunchServices*.csstore; do
      [ -e "$f" ] || continue
      [ -f "$f" ] && [ ! -L "$f" ] || {{ echo '@@REFUSED unsafe LaunchServices cache'; exit 3; }}
      n=${{f##*/}}
      case "$n" in *[!A-Za-z0-9._-]*) echo '@@REFUSED unexpected LaunchServices cache name'; exit 3;; esac
      echo "@@CACHE $dn $n $(sha256sum "$f" | cut -d' ' -f1)"
    done
  done
fi
"#,
        root = root,
        remote = remote,
        build = BUILD,
        tree = TREE,
        springboard = SPRINGBOARD,
        internal_daemon = INTERNAL_DAEMON,
    );
    let result = adb.root(&preflight)?;
    if !result.ok() {
        let _ = adb.root(&format!("rm -rf '{remote}'"));
        bail!("companion repair preflight failed:\n{}{}", result.out, result.err);
    }
    let (work, _cleanup) = local_temp()?;
    let local_root = work.join("root");
    fs::create_dir(&local_root)?;
    for name in ["SystemVersion.plist", "DeviceTree"] {
        adb.pull(&format!("{remote}/{name}"), &work.join(name).display().to_string())?;
    }
    fs::create_dir_all(local_root.join("System/Library/CoreServices"))?;
    fs::create_dir_all(local_root.join("System/Library/Caches/idroid"))?;
    fs::rename(work.join("SystemVersion.plist"), local_root.join(BUILD))?;
    fs::rename(work.join("DeviceTree"), local_root.join(TREE))?;
    let build = oneios_fwprep::install::root_build(&local_root)?;
    let verified = super::prepare_v54::supported_build(&build)
        .with_context(|| format!("companion repair does not support V54 build {build}"))?;
    let tree = local_root.join(TREE);
    ensure!(
        fs::metadata(&tree)?.len() == verified.tree_size && sha(&tree)? == verified.tree_sha,
        "companion repair DeviceTree does not match verified V54 build {build}"
    );

    let mut layouts = Vec::new();
    let mut present = Vec::new();
    let mut changes = Vec::new();
    let mut placed = false;
    for name in LAYOUTS {
        let Some(hash) = result.out.lines().find_map(|line| {
            line.strip_prefix("@@LAYOUT ").and_then(|s| s.strip_prefix(name)).and_then(|s| s.strip_prefix(' '))
        }) else {
            continue;
        };
        let path = work.join(name);
        adb.pull(&format!("{remote}/{name}"), &path.display().to_string())?;
        ensure!(sha(&path)? == hash, "{name} changed while being read; no repair applied");
        let raw = fs::read(&path)?;
        let pinned =
            pin_bundle_in_icon_state(&raw, ONEIOS_APP_BUNDLE_ID).map_err(|e| anyhow::anyhow!("{name}: {e}"))?;
        let is_placed = contains_bundle(&raw).unwrap_or(false);
        placed |= is_placed;
        if pinned == raw && !is_placed {
            bail!("{name} cannot safely accept an app placement; no repair applied");
        }
        present.push((name, hash.to_owned()));
        if pinned != raw {
            let staged = work.join(format!("new-{name}"));
            fs::write(&staged, pinned)?;
            let new_hash = sha(&staged)?;
            changes.push((name, hash.to_owned(), staged, new_hash));
        }
        layouts.push(name);
    }
    ensure!(!layouts.is_empty(), "no saved SpringBoard layout exists; refusing to create or reset one");

    let caches: Vec<(String, String, String)> = result
        .out
        .lines()
        .filter_map(|line| {
            let mut fields = line.strip_prefix("@@CACHE ")?.split_ascii_whitespace();
            let daemon = fields.next()?.to_owned();
            let name = fields.next()?.to_owned();
            let hash = fields.next()?.to_owned();
            let safe = |s: &str| s.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b));
            (fields.next().is_none() && safe(&daemon) && safe(&name)).then_some((daemon, name, hash))
        })
        .collect();
    for (idx, (_, _, path, _)) in changes.iter().enumerate() {
        adb.push(&path.display().to_string(), &format!("{remote}/new-{idx}"))?;
    }

    let mut publish = format!(
        r#"set -eu
R='{root}'
P='{remote}'
B='/data/local/tmp/oneios/companion-repair-backup-{nonce:x}'
mkdir -m 0700 "$B" || {{ echo '@@REFUSED backup path exists'; exit 3; }}
rollback() {{
  rc=$?
  if [ "$rc" -ne 0 ]; then
"#,
        root = root,
        remote = remote,
        nonce = nonce,
    );
    for (idx, (name, old_hash, _, _)) in changes.iter().enumerate() {
        publish.push_str(&format!(
            "    rm -f \"$R/{SPRINGBOARD}/{name}.oneios-part\" \"$R/{SPRINGBOARD}/{name}.rollback\"\n    if [ -f \"$B/layout-{idx}\" ]; then cp -p --preserve=cx \"$B/layout-{idx}\" \"$R/{SPRINGBOARD}/{name}.rollback\" && mv -f \"$R/{SPRINGBOARD}/{name}.rollback\" \"$R/{SPRINGBOARD}/{name}\" || :; fi\n"
        ));
        let _ = old_hash;
    }
    for (idx, (daemon, name, _)) in caches.iter().enumerate() {
        publish.push_str(&format!(
            "    if [ -f \"$B/cache-{idx}\" ] && [ ! -e \"$R/{INTERNAL_DAEMON}/{daemon}/Library/Caches/{name}\" ]; then cp -p --preserve=cx \"$B/cache-{idx}\" \"$R/{INTERNAL_DAEMON}/{daemon}/Library/Caches/{name}\" || :; fi\n"
        ));
    }
    publish.push_str("  fi\n}\ntrap rollback EXIT\n");
    for (name, hash) in &present {
        publish.push_str(&format!(
            "f=\"$R/{SPRINGBOARD}/{name}\"; [ -f \"$f\" ] && [ ! -L \"$f\" ] && [ \"$(sha256sum \"$f\" | cut -d' ' -f1)\" = '{hash}' ] || {{ echo '@@REFUSED {name} changed since inspection'; exit 3; }}\n"
        ));
    }
    for (daemon, name, hash) in &caches {
        publish.push_str(&format!(
            "f=\"$R/{INTERNAL_DAEMON}/{daemon}/Library/Caches/{name}\"; [ -f \"$f\" ] && [ ! -L \"$f\" ] && [ \"$(sha256sum \"$f\" | cut -d' ' -f1)\" = '{hash}' ] || {{ echo '@@REFUSED LaunchServices cache changed since inspection'; exit 3; }}\n"
        ));
    }
    for (idx, (name, hash, _, _)) in changes.iter().enumerate() {
        publish.push_str(&format!(
            "cp -p --preserve=cx \"$R/{SPRINGBOARD}/{name}\" \"$B/layout-{idx}\"\n[ \"$(sha256sum \"$B/layout-{idx}\" | cut -d' ' -f1)\" = '{hash}' ] || {{ echo '@@REFUSED backup verification failed'; exit 3; }}\n"
        ));
    }
    for (idx, (daemon, name, hash)) in caches.iter().enumerate() {
        publish.push_str(&format!(
            "cp -p --preserve=cx \"$R/{INTERNAL_DAEMON}/{daemon}/Library/Caches/{name}\" \"$B/cache-{idx}\"\n[ \"$(sha256sum \"$B/cache-{idx}\" | cut -d' ' -f1)\" = '{hash}' ] || {{ echo '@@REFUSED cache backup verification failed'; exit 3; }}\n"
        ));
    }
    for (idx, (name, _, _, new_hash)) in changes.iter().enumerate() {
        publish.push_str(&format!(
            "cp -p --preserve=cx \"$R/{SPRINGBOARD}/{name}\" \"$R/{SPRINGBOARD}/{name}.oneios-part\"\ncat \"$P/new-{idx}\" > \"$R/{SPRINGBOARD}/{name}.oneios-part\"\n[ \"$(sha256sum \"$R/{SPRINGBOARD}/{name}.oneios-part\" | cut -d' ' -f1)\" = '{new_hash}' ] || {{ echo '@@REFUSED staged layout verification failed'; exit 3; }}\nmv -f \"$R/{SPRINGBOARD}/{name}.oneios-part\" \"$R/{SPRINGBOARD}/{name}\"\n"
        ));
    }
    for (daemon, name, _) in &caches {
        publish.push_str(&format!("rm -f \"$R/{INTERNAL_DAEMON}/{daemon}/Library/Caches/{name}\"\n"));
    }
    publish.push_str("sync\ntrap - EXIT\n");
    if changes.is_empty() && caches.is_empty() {
        publish.push_str("echo '@@COMPANION_ALREADY_PLACED cache=absent'\n");
    } else {
        publish.push_str(&format!("echo '@@COMPANION_REPAIRED placed_before={} backup='\"$B\"\n", u8::from(placed)));
    }
    let result = adb.root(&publish)?;
    if !result.ok() {
        let _ = adb.root(&format!("rm -rf '{remote}'"));
        bail!("companion repair publication failed:\n{}{}", result.out, result.err);
    }
    let _ = adb.root(&format!("rm -rf '{remote}'"));
    for line in result.out.lines().filter(|line| line.starts_with("@@COMPANION_")) {
        println!("{line}");
    }
    Ok(())
}
