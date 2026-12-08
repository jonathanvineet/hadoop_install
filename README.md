# One-click Hadoop + Java installer for Windows 11

Double-click **`install-hadoop.cmd`** and accept the UAC prompt. That's it.

It installs, configures and tests a single-node (pseudo-distributed) Hadoop cluster:

| Step | What happens |
|---|---|
| 1. Checks | Admin rights, 64-bit Windows, free disk (≥ 4 GB), RAM, `tar.exe` |
| 2. Java | Eclipse Temurin JDK 8 → `C:\hadoop\java\jdk8u…` (SHA-256 verified) |
| 3. Hadoop | Apache Hadoop 3.3.6 → `C:\hadoop\hadoop-3.3.6` (SHA-512 verified, mirror fallback, resumable) |
| 4. Native | `winutils.exe` + `hadoop.dll` for 3.3.6 (hash-pinned), VC++ 2015-2022 runtime if missing |
| 5. Ports | Finds ports blocked by other apps or Hyper-V/WSL reservations and picks free ones |
| 6. Config | `core-site`, `hdfs-site`, `mapred-site`, `yarn-site`, `hadoop-env.cmd` (originals backed up) |
| 7. Env vars | System `JAVA_HOME`, `HADOOP_HOME`, `PATH` (old values backed up; conflicting user-level vars and other Hadoop installs on PATH removed) |
| 8. Windows | Grants "Create symbolic links" (needed by YARN), firewall rule for Java (local subnet only) |
| 9. Self-test | `java -version`, `hadoop version`, native lib, format HDFS, start NameNode + DataNode, HDFS write/read, start ResourceManager + NodeManager, run a WordCount MapReduce job and check the result |

Everything lives in `C:\hadoop` (no spaces — Hadoop breaks on paths like `C:\Program Files`).

## Errors

- Every command's output is logged in `C:\hadoop\installer-logs\run-<time>\`.
- When something fails, the installer shows the last log lines and a plain-English **likely cause** (port conflicts, missing VC++ runtime, wrong Java, clusterID mismatch, full disk, missing symlink privilege, …).
- Some errors are fixed automatically: corrupt downloads, NameNode/DataNode clusterID mismatch, damaged NameNode metadata, blocked ports, stray `hadoop.dll` in System32, missing VC++ runtime, leftover Hadoop processes.
- **Just run it again.** Finished steps are skipped, downloads are cached, and the self-test runs every time.

## After installing

Open a **new** terminal (so the new PATH applies):

```
start-dfs.cmd        :: HDFS  -> http://localhost:9870
start-yarn.cmd       :: YARN  -> http://localhost:8088
jps
hdfs dfs -mkdir /user
stop-yarn.cmd
stop-dfs.cmd
```

## Options

```
install-hadoop.cmd              install / repair + self-test
install-hadoop.cmd uninstall    remove C:\hadoop, env vars, firewall rule
set HADOOP_INSTALL_ROOT=D:\hadoop & install-hadoop.cmd    install elsewhere (no spaces)
```

**No internet / proxy blocks downloads?** Put `hadoop-3.3.6.tar.gz`, the Temurin JDK 8 `.zip`, `winutils.exe` and `hadoop.dll` next to `install-hadoop.cmd`. The installer uses them instead of downloading.

## Notes

- The YARN symbolic-link right applies after your next sign-in. Until then, run `start-yarn.cmd` from an Administrator terminal if MapReduce jobs fail with error 1314.
- If you edit the file, keep CRLF line endings (`.gitattributes` enforces this). With LF-only endings, `cmd.exe` misreads the launcher.
# hadoop_install
