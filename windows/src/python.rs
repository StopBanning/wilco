//! Which Python runs hear.py: the `py` launcher, or the python.exe on the PATH. Each one found is started once, because a
//! file with that name proves nothing: a PC without Python has a python.exe of Windows' own that only leads to the
//! Store, and a launcher can be there with nothing to launch.

use std::ffi::OsStr;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// It says its version, and ends well when hear.py can run on it.
const ASK: &str = "import sys; print('%d.%d.%d' % sys.version_info[:3]); sys.exit(sys.version_info < (3, 9))";
const LIMIT: Duration = Duration::from_secs(8);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Python {
    pub path: PathBuf,
    pub version: String,
}

/// The one Wilco uses: VD_PYTHON when it names one that runs, else the first that is found. Found once, it is remembered
/// for as long as its file is there. While there is none, every call looks again, so one just installed is noticed.
pub fn find() -> Option<Python> {
    static FOUND: Mutex<Option<Python>> = Mutex::new(None);
    let mut found = FOUND.lock().unwrap_or_else(|e| e.into_inner());
    if !found.as_ref().is_some_and(|p| there(&p.path)) {
        let env = |k: &str| std::env::var_os(k);
        let mut all: Vec<PathBuf> = env("VD_PYTHON").filter(|p| !p.is_empty()).map(PathBuf::from).into_iter().collect();
        all.extend(places(env("WINDIR").as_deref(), env("LOCALAPPDATA").as_deref(), env("PATH").as_deref()));
        *found = first(&all, LIMIT);
    }
    found.clone()
}

/// Where one may be, in the order they are tried. The launcher comes first, because it knows every Python on the PC: the
/// one for everybody, then the one for this person. That one's folder is added to the PATH when it is installed, which
/// a Wilco that was open before doesn't see, so it is looked at by name.
pub fn places(windir: Option<&OsStr>, local: Option<&OsStr>, path: Option<&OsStr>) -> Vec<PathBuf> {
    let mut out = vec![];
    if let Some(d) = windir {
        out.push(Path::new(d).join("py.exe"));
    }
    if let Some(d) = local {
        out.push(Path::new(d).join("Programs").join("Python").join("Launcher").join("py.exe"));
    }
    let dirs: Vec<PathBuf> = path.map(|p| std::env::split_paths(p).filter(|d| d.is_absolute()).collect()).unwrap_or_default();
    for name in ["py.exe", "python.exe"] {
        out.extend(dirs.iter().map(|d| d.join(name)));
    }
    let mut seen = std::collections::HashSet::new();
    out.retain(|p| there(p) && seen.insert(p.clone()));
    out
}

/// Not `is_file`: the Store's python.exe is a link that only Windows itself follows.
fn there(p: &Path) -> bool {
    std::fs::symlink_metadata(p).map(|m| !m.is_dir()).unwrap_or(false)
}

fn first(places: &[PathBuf], limit: Duration) -> Option<Python> {
    places.iter().find_map(|p| ask(p, limit).map(|version| Python { path: p.clone(), version }))
}

/// What goes before hear.py's own arguments: the launcher is told to take a Python 3.
pub fn first_args(p: &Path) -> &'static [&'static str] {
    let launcher = p.file_name().is_some_and(|n| n.eq_ignore_ascii_case("py.exe"));
    if launcher { &["-3"] } else { &[] }
}

/// Its version, if it starts and hear.py can run on it.
fn ask(p: &Path, limit: Duration) -> Option<String> {
    let mut cmd = Command::new(p);
    cmd.args(first_args(p)).args(["-I", "-c", ASK]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000); // no window of its own
    }
    let mut child = cmd.spawn().ok()?;
    let from = Instant::now();
    let good = loop {
        match child.try_wait() {
            Ok(Some(end)) => break end.success(),
            Ok(None) if from.elapsed() < limit => std::thread::sleep(Duration::from_millis(5)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    let mut said = String::new();
    child.stdout.take()?.read_to_string(&mut said).ok()?;
    let version = said.trim();
    (good && !version.is_empty()).then(|| version.to_string())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// A folder of its own for one test, with programs that are small shell scripts.
    struct Pc(PathBuf);
    impl Pc {
        fn new(name: &str) -> Pc {
            let d = std::env::temp_dir().join(format!("wilco-python-{name}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&d);
            std::fs::create_dir_all(&d).unwrap();
            Pc(d)
        }
        fn program(&self, at: &str, script: &str) -> PathBuf {
            let p = self.0.join(at);
            std::fs::create_dir_all(p.parent().unwrap()).unwrap();
            std::fs::write(&p, format!("#!/bin/sh\n{script}\n")).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
            p
        }
        fn dir(&self, at: &str) -> PathBuf {
            self.0.join(at)
        }
        /// What is found with this PATH, and how it is named from this folder.
        fn found(&self, path: &[&str]) -> Option<(String, String)> {
            let path = std::env::join_paths(path.iter().map(|d| self.dir(d))).unwrap();
            let all = places(Some(self.dir("windows").as_os_str()), Some(self.dir("local").as_os_str()), Some(&path));
            first(&all, Duration::from_millis(1500))
                .map(|p| (p.path.strip_prefix(&self.0).unwrap().to_string_lossy().to_string(), p.version))
        }
    }
    impl Drop for Pc {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    const STORE: &str = "echo 'Python was not found; run without arguments to install from the Microsoft Store' >&2; exit 49";
    const GOOD: &str = "echo 3.13.1";
    fn at(place: &str, version: &str) -> Option<(String, String)> {
        Some((place.into(), version.into()))
    }

    #[test]
    fn python_exe_is_enough_without_a_launcher() {
        let pc = Pc::new("plain");
        assert_eq!(pc.found(&["bin"]), None);
        pc.program("bin/python.exe", GOOD);
        assert_eq!(pc.found(&["bin"]), at("bin/python.exe", "3.13.1"));
    }

    #[test]
    fn windows_own_python_exe_that_leads_to_the_store_is_not_one() {
        let pc = Pc::new("store");
        pc.program("apps/python.exe", STORE);
        assert_eq!(pc.found(&["apps"]), None);
        pc.program("bin/python.exe", GOOD);
        assert_eq!(pc.found(&["apps", "bin"]), at("bin/python.exe", "3.13.1"));
    }

    #[test]
    fn a_launcher_installed_for_one_person_is_found_without_the_path() {
        let pc = Pc::new("launcher");
        // It is asked for a Python 3; python.exe isn't.
        pc.program("local/Programs/Python/Launcher/py.exe", "[ \"$1\" = -3 ] && echo 3.12.4");
        pc.program("bin/python.exe", "[ \"$1\" = -I ] && echo 3.9.0");
        assert_eq!(pc.found(&["bin"]), at("local/Programs/Python/Launcher/py.exe", "3.12.4"));
        pc.program("windows/py.exe", "echo 3.14.0");
        assert_eq!(pc.found(&["bin"]), at("windows/py.exe", "3.14.0"));
    }

    #[test]
    fn a_launcher_with_nothing_to_launch_does_not_hide_a_python() {
        let pc = Pc::new("empty");
        pc.program("windows/py.exe", "echo 'No installed Python found!' >&2; exit 103");
        assert_eq!(pc.found(&["bin"]), None);
        pc.program("bin/python.exe", GOOD);
        assert_eq!(pc.found(&["bin"]), at("bin/python.exe", "3.13.1"));
    }

    #[test]
    fn one_that_is_too_old_or_never_answers_is_passed_over() {
        let pc = Pc::new("old");
        pc.program("old/python.exe", "echo 3.8.10; exit 1");
        pc.program("stuck/python.exe", "exec sleep 20");
        pc.program("bin/python.exe", GOOD);
        let from = Instant::now();
        assert_eq!(pc.found(&["old", "stuck", "bin"]), at("bin/python.exe", "3.13.1"));
        assert!(from.elapsed() < Duration::from_secs(8));
    }

    #[test]
    fn the_question_itself_works_on_a_real_python() {
        let real = Path::new("/usr/bin/python3");
        if there(real) {
            let v = ask(real, LIMIT).expect("this Mac's Python is 3.9 or later");
            assert!(v.starts_with("3."), "{v}");
        }
    }
}
