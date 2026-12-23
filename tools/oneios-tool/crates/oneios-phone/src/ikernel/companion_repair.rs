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
        "set -eu\nR='{root}'\nP='{remote}'\nB='/data/local/tmp/oneios/companion-repair-backup-{nonce:x}'\nmkdir -m 0700 \"$B\" || exit 3\n"
    );
    publish.push_str(TRANSACTION_HELPERS);
    publish.push_str("rollback() {\n  rc=$?; trap - EXIT; set +e; failed=0\n  if [ \"$rc\" -ne 0 ]; then\n");
    for (idx, (name, old_hash, _, new_hash)) in changes.iter().enumerate() {
        publish.push_str(&format!(
            "    f=\"$R/{SPRINGBOARD}/{name}\"; if [ -n \"${{part_{idx}:-}}\" ]; then rm -f \"$part_{idx}\"; fi\n    if [ \"${{layout_{idx}:-0}}\" = 1 ]; then restore_file \"$B/layout-{idx}\" \"$f\" '{old_hash}' '{new_hash}' || failed=1; fi\n"
        ));
    }
    for (idx, (daemon, name, hash)) in caches.iter().enumerate() {
        publish.push_str(&format!(
            "    if [ \"${{cache_{idx}:-0}}\" = 1 ]; then restore_file \"$B/cache-{idx}\" \"$R/{INTERNAL_DAEMON}/{daemon}/Library/Caches/{name}\" '{hash}' absent || failed=1; fi\n"
        ));
    }
    publish.push_str("  fi\n  if [ \"$failed\" -ne 0 ]; then echo \"@@ROLLBACK_FAILED backup=$B\" >&2; exit 4; fi\n  exit \"$rc\"\n}\ntrap rollback EXIT\n");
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
        publish.push_str(&format!("backup_file \"$R/{SPRINGBOARD}/{name}\" \"$B/layout-{idx}\" '{hash}'\n"));
    }
    for (idx, (daemon, name, hash)) in caches.iter().enumerate() {
        publish.push_str(&format!(
            "backup_file \"$R/{INTERNAL_DAEMON}/{daemon}/Library/Caches/{name}\" \"$B/cache-{idx}\" '{hash}'\n"
        ));
    }
    for (idx, (name, old_hash, _, new_hash)) in changes.iter().enumerate() {
        publish.push_str(&format!(
            "f=\"$R/{SPRINGBOARD}/{name}\"; part_{idx}=$(mktemp \"$f.oneios.XXXXXX\"); t=\"$part_{idx}\"\ncp -p --preserve=cx \"$f\" \"$t\"\ncat \"$P/new-{idx}\" > \"$t\"\ncheck_file \"$t\" '{new_hash}' || exit 3\ncheck_file \"$f\" '{old_hash}' || {{ echo '@@REFUSED layout changed during staging'; exit 3; }}\nlayout_{idx}=1\nmv -f \"$t\" \"$f\"\n"
        ));
    }
    for (idx, (daemon, name, hash)) in caches.iter().enumerate() {
        publish.push_str(&format!("f=\"$R/{INTERNAL_DAEMON}/{daemon}/Library/Caches/{name}\"\ncheck_file \"$f\" '{hash}' || {{ echo '@@REFUSED cache changed during staging'; exit 3; }}\ncache_{idx}=1\nrm -f \"$f\"\n"));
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

const TRANSACTION_HELPERS: &str = r#"
check_file() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ]
}
backup_file() {
    cp -p --preserve=cx "$1" "$2.part" && check_file "$2.part" "$3" && mv "$2.part" "$2" ||
        { echo "@@REFUSED backup failed: $2" >&2; return 3; }
}
restore_file() {
    # Intent is armed before rename/unlink. If it never happened, leave the inode alone.
    check_file "$2" "$3" && return 0
    if [ "$4" = absent ]; then
        [ ! -e "$2" ] && [ ! -L "$2" ] || return 1
    else
        check_file "$2" "$4" || return 1
    fi
    check_file "$1" "$3" || return 1
    tmp=$(mktemp "$2.rollback.XXXXXX") || return 1
    cp -p --preserve=cx "$1" "$tmp" && check_file "$tmp" "$3" && mv -f "$tmp" "$2" && return 0
    rm -f "$tmp"; return 1
}
"#;

#[cfg(all(test, target_os = "linux"))]
mod rollback_tests {
    use super::TRANSACTION_HELPERS;
    use std::process::Command;

    #[test]
    fn restore_only_known_replacements_or_removed_caches() {
        let script = format!(
            "{TRANSACTION_HELPERS}{}",
            r#"
set -eu
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cd "$d"
# Translate the Android toybox cp metadata flag for this Linux fixture.
cp() { command cp "$1" --preserve=xattr "$3" "$4"; }
hash() { sha256sum "$1" | cut -d' ' -f1; }
printf original > live
old=$(hash live)
backup_file live backup "$old"
printf replacement > live
new=$(hash live)
restore_file backup live "$old" "$new"
check_file live "$old"
printf concurrent > live
other=$(hash live)
if restore_file backup live "$old" "$new"; then exit 1; fi
check_file live "$other"
rm live
restore_file backup live "$old" absent
check_file live "$old"
"#
        );
        assert!(Command::new("sh").args(["-c", &script]).status().unwrap().success());
    }

    #[test]
    fn partial_or_corrupt_backup_is_never_eligible() {
        let script = format!(
            "{TRANSACTION_HELPERS}{}",
            r#"
set -eu
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
cd "$d"
printf 'original' > live
hash=$(sha256sum live | cut -d' ' -f1)
cp() { printf 'partial' > "$4"; return "$injected_status"; }
for injected_status in 1 0; do
    if backup_file live backup "$hash"; then exit 1; fi
    test ! -e backup && test -f backup.part
    check_file live "$hash"
done
"#
        );
        assert!(Command::new("sh").args(["-c", &script]).status().unwrap().success());
    }
}
