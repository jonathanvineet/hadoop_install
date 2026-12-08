# hadoop_install

One-click Hadoop + Java installer for Windows 11, following the GeeksforGeeks guide
[How to Install Single Node Cluster Hadoop on Windows](https://www.geeksforgeeks.org/installation-guide/how-to-install-single-node-cluster-hadoop-on-windows/).

Double-click **`install-hadoop.cmd`** and accept the UAC prompt. That's it.

## What it does (guide step → installer)

| Guide step | Installer |
|---|---|
| Prerequisite: Java JDK | Eclipse Temurin **JDK 8** extracted to **`C:\Java`** (SHA-256 verified). If `C:\Java` already has Java 8/11 it is reused; if it holds something else, the JDK goes to `C:\Java\jdk8` instead and nothing is overwritten. |
| 1. `javac -version` | Checked in the self-test |
| 2. Extract Hadoop | Apache **Hadoop 3.3.6** to **`C:\hadoop-3.3.6`** (SHA-512 verified, mirror fallback, resumable) |
| 3–5. Environment variables | System **`JAVA_HOME=C:\Java`**, **`HADOOP_HOME=C:\hadoop-3.3.6`**, **`PATH`** += `C:\Java\bin`, `C:\hadoop-3.3.6\bin`, `C:\hadoop-3.3.6\sbin` |
| 6.1 core-site.xml | `fs.defaultFS = hdfs://localhost:9000` |
| 6.2 mapred-site.xml | `mapreduce.framework.name = yarn` |
| 6.3 hdfs-site.xml | `dfs.replication = 1`, `dfs.namenode.name.dir = C:\hadoop-3.3.6\data\namenode`, `dfs.datanode.data.dir = C:\hadoop-3.3.6\data\datanode` |
| 6.4 yarn-site.xml | `yarn.nodemanager.aux-services = mapreduce_shuffle`, shuffle class `org.apache.hadoop.mapred.ShuffleHandler` |
| 6.5 hadoop-env.cmd | `set JAVA_HOME=C:\Java` |
| 6.6 folders | `C:\hadoop-3.3.6\data`, `data\namenode`, `data\datanode` |
| 7. Format | `hdfs namenode -format` (only the first time, so existing HDFS data is kept) |
| 8. Start | **`start-all.cmd`**: the four "Apache Hadoop Distribution" windows open (namenode, datanode, resourcemanager, nodemanager) |
| 9–10. Web UIs | Checks http://localhost:8088 (YARN) and http://localhost:9870 (HDFS) |

### Changes from the guide

The guide was written for Hadoop 2.8.0. Hadoop 3 on Windows needs a few extra things, so the installer also does these:

- **`winutils.exe` + `hadoop.dll`** built for 3.3.6 go into `bin` (the guide's screenshots replace the bin folder), plus the VC++ 2015-2022 runtime they need.
- **NameNode web UI is port 9870**, not 50070 (Hadoop 3 changed it).
- The guide's yarn-site property name `yarn.nodemanager.auxservices.mapreduce.shuffle.class` is a typo. The correct name, `yarn.nodemanager.aux-services.mapreduce_shuffle.class`, is used.
- `mapred-site.xml` gets `mapreduce.application.classpath` and `HADOOP_MAPRED_HOME`. Without them every MapReduce job fails with *Could not find or load main class …MRAppMaster*.
- `core-site.xml` gets `hadoop.tmp.dir`, and `yarn-site.xml` gets `env-whitelist`, `vmem-check-enabled=false` and a disk-full threshold. These avoid common Windows failures.
- The `-force` flag is added to the format command because the namenode folder already exists (step 6.6), which would otherwise trigger an interactive Y/N prompt.
- If a default port is taken (by another program or a Hyper-V/WSL reservation), a free one is chosen and written into the config.
- Your account gets the "Create symbolic links" right, which YARN needs, and a firewall rule for Java is added (local subnet only).

## Self-test

`java -version`, `javac -version`, `hadoop version`, native library, `hdfs namenode -format`, `start-all.cmd` (NameNode, DataNode, ResourceManager, NodeManager), HDFS write/read, `jps` shows all 4 daemons, both web UIs, and a WordCount MapReduce job with its result checked.

When it finishes, **Hadoop stays running**. In a **new** command prompt:

```
jps
hdfs dfs -ls /
stop-all.cmd
start-all.cmd
```

## Errors

- Every command's output is logged in `C:\hadoop-installer\logs\run-<time>\`.
- On failure the installer shows the last output lines and a plain-English **likely cause** (port conflicts, missing VC++ runtime, wrong Java, clusterID mismatch, full disk, missing symlink right, …).
- Automatically fixed: corrupt downloads, NameNode/DataNode clusterID mismatch, damaged NameNode metadata, busy ports, stray `hadoop.dll` in System32, missing VC++ runtime, already-running Hadoop.
- **Just run it again.** Finished steps are skipped, downloads are cached, and the self-test runs every time.

## Options

```
install-hadoop.cmd              install / repair + self-test
install-hadoop.cmd uninstall    remove C:\hadoop-3.3.6, C:\hadoop-installer, the JDK it installed, env vars, firewall rule
```

**Offline or behind a proxy?** Put `hadoop-3.3.6.tar.gz`, the Temurin JDK 8 `.zip`, `winutils.exe` and `hadoop.dll` next to `install-hadoop.cmd`. The installer uses those files instead of downloading them.

## Notes

- The symbolic-link right applies after your next sign-in. Until then, if MapReduce jobs fail with error 1314, run `start-all.cmd` from an Administrator command prompt.
- Keep CRLF line endings if you edit `install-hadoop.cmd` (`.gitattributes` enforces this).
