# Slurm Docker 開發叢集(24.05.4)

七個容器、一份共用 image(Slurm 24.05.4,原始碼編譯):

| 服務 | 角色 | 說明 |
|---|---|---|
| `mysql` | - | MariaDB,slurmdbd 的 accounting 儲存 |
| `slurmdbd` | accounting daemon | 連 mysql,提供 job/association 歷史紀錄 |
| `controller` | slurmctld | 排程主控,`hostname=controller` |
| `c1`, `c2` | slurmd | 2 個 compute node |
| `login` | 登入節點 | 跑 sshd,對外開 `localhost:2222`,帳號 `testuser`/`testuser` |
| `slurmrestd` | REST API | 對外開 `localhost:6820`,JWT 認證,API 版本 `v0.0.40` |

已完整驗證可用:`sinfo`/`squeue`/`sbatch`/`scancel`/`sacct`/`scontrol show partition,node,job`,以及 REST API 的 `ping`/`nodes`/`partitions`/`jobs`(送出、查詢、刪除)、`slurmdb` accounting 查詢。每次修改都以「完全刪掉 volume 重來」驗證過可重現。

---

## SOP:在全新環境從零建置

只需要 Docker + Docker Compose v2,不需要其他前置套件(Slurm 由原始碼在 image 內編譯)。

```bash
# 1. 取得專案(這個資料夾整個複製/clone 到新環境即可,不依賴外部路徑)
cd slurm-cluster

# 2. 產生本機專用的 munge key、JWT 簽章 key(僅供 dev/test,已被 .gitignore 排除)
./generate-secrets.sh

# 3. Build image:編譯 Slurm 24.05.4 原始碼成 RPM 並安裝(第一次約 3-5 分鐘)
docker compose build

# 4. 啟動全部 7 個容器
docker compose up -d

# 5. 等待約 10 秒讓所有 daemon 完成啟動,然後確認狀態
docker compose ps -a          # 全部應為 Up / mysql 為 (healthy)
docker compose exec controller sinfo   # 應顯示兩個 idle 的 compute node
```

看到

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
debug*       up   infinite      2   idle c[1-2]
```

就代表叢集已經完全就緒。

### 关键设计:設定/密鑰烘焙進 image,而非 bind mount

`config/`、`secrets/` 底下的檔案(`slurm.conf`、`cgroup.conf`、`slurmdbd.conf.template`、`munge.key`、`jwt_hs256.key`)都是在 build time 用 `COPY` 烘焙進 image,**不是** runtime bind mount。這是刻意的:有些 Docker 執行環境(例如這個專案原本開發時所在的 devcontainer,其 Docker daemon 實際跑在別的 host/VM 上)的檔案共享白名單不包含 repo checkout 路徑,bind mount 在那類環境會直接失敗(`mounts denied`)。烘焙進 image 完全繞開這個問題,代價是**改設定後要 `docker compose build`,不能只 `restart`**:

```bash
# 改了 config/*.conf 或想輪替 secrets/*.key 之後:
docker compose build
docker compose up -d
```

### 徹底重來(清掉所有狀態)

```bash
docker compose down -v   # 連同 volume 一起砍掉(job 歷史、slurmctld 狀態、mysql 資料都會清空)
docker compose up -d
```

---

## 用 CLI 測試

```bash
# 從 login node 送一個 batch job
docker compose exec login bash -c 'sbatch --wrap="hostname" -o /home/testuser/out.log'
docker compose exec controller squeue
docker compose exec login cat /home/testuser/out.log

# 查看 partition / node 詳情
docker compose exec controller scontrol show partition
docker compose exec controller scontrol show node c1

# 取消一個正在跑的 job
docker compose exec login bash -c 'sbatch --wrap="sleep 60" -o /home/testuser/sleep.log'
docker compose exec controller squeue                # 記下 JOBID
docker compose exec controller scancel <JOBID>

# accounting 歷史(需要 slurmdbd 正常運作,已驗證)
docker compose exec controller sacct --format=JobID,JobName,State,ExitCode,Elapsed

# 互動式 job / 直接在 node 上跑
docker compose exec login bash -c 'srun hostname'
```

或直接 ssh 進 login node(需要你的 Docker 環境把 published port 轉發到你實際存取的 localhost;純粹從 devcontainer 內部 shell 執行 docker 指令不一定能直接連到,見下方「連線注意事項」):

```bash
ssh -p 2222 testuser@localhost   # 密碼 testuser
```

---

## 用 REST API 測試(slurmrestd, JWT 認證)

在 controller 上以 `testuser` 身分產生一個 JWT token:

```bash
TOKEN=$(docker compose exec controller runuser -u testuser -- scontrol token username=testuser | cut -d= -f2)
```

已驗證可用的呼叫(API 版本 `v0.0.40`,對應這次編譯出的 Slurm 24.05.4):

```bash
# 存活檢查
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurm/v0.0.40/ping | jq

# 叢集節點 / partition
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurm/v0.0.40/nodes | jq
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurm/v0.0.40/partitions | jq

# 送出 job(以 JSON 描述 script + job 參數)
curl -s -X POST -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     -H "Content-Type: application/json" \
     -d '{"script": "#!/bin/bash\nsleep 10\nhostname", "job": {"name": "rest-job", "tasks": 1, "current_working_directory": "/tmp", "environment": {"PATH": "/bin:/usr/bin"}}}' \
     http://localhost:6820/slurm/v0.0.40/job/submit | jq
# 回應內的 job_id 用於後續查詢/取消

# 查詢單一 job / 全部 active job
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurm/v0.0.40/job/<JOBID> | jq
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurm/v0.0.40/jobs | jq

# 取消 job(HTTP DELETE)
curl -s -X DELETE -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurm/v0.0.40/job/<JOBID> | jq

# accounting 歷史(slurmdb,而非 slurmctld 的 slurm 端點)
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/slurmdb/v0.0.40/jobs | jq

# 探索所有可用路徑(若之後編譯出不同 openapi 版本字串,先跑這個確認)
curl -s -H "X-SLURM-USER-NAME: testuser" -H "X-SLURM-USER-TOKEN: $TOKEN" \
     http://localhost:6820/openapi/v3 | jq 'keys'
docker compose exec slurmrestd slurmrestd -s list
```

若無法從**你所在的 shell** 連到 `localhost:6820` / `localhost:2222`,但服務本身正常(可用 `docker compose exec controller bash -c "curl ... http://slurmrestd:6820/..."` 從叢集內部驗證成功),多半是你目前存取 Docker 的方式(例如某些 devcontainer/遠端 Docker daemon 設定)把 published port 綁在别的 host 網路上,不在你目前 shell 的 network namespace 內 —— 檢查 VS Code 的 port forwarding 或你實際的 Docker context。

---

## 修改設定

`config/` 底下的檔案是烘焙進 image 的,改完之後要重新 build 才會生效:

```bash
docker compose build
docker compose up -d
```

---

## 除錯過程中修好的問題(供未來版本升級/移植參考)

這些是把這份環境從「build 失敗」調到「全功能可用」過程中實際踩到、並修正的問題:

1. **RPM build 缺依賴**:`rpmbuild -ta` 需要 `autoconf`、`automake`、`libtool`(原始 Dockerfile 沒裝)。
2. **munge 目錄擁有者**:`munged` 以 root 啟動、內部才切到 munge 使用者;它的目錄安全檢查發生在**切換之前**,所以 key 檔和狀態目錄必須屬於 `root`,不是 `munge`(直覺上會覺得該給 munge,但那樣反而啟動失敗)。
3. **slurmd 連 host 的 systemd/dbus 建立 cgroup scope**:容器內沒有這個 dbus socket。用 `cgroup.conf` 的 `CgroupPlugin=disabled` 完全跳過 cgroup(這個容器沒有做 cgroup delegation,本來就不需要真的資源隔離)。
4. **slurmrestd 拒絕以 root 執行**:這個版本預設不給 root/SlurmUser 執行 slurmrestd。用 `SLURMRESTD_SECURITY=disable_user_check` 關掉這個檢查(dev/test 用法,對應舊版 README 就已經記載的「root 執行以代表任意使用者」設計)。
5. **slurmrestd 的 unshare(2) 沙盒失敗**:容器沒有 `CAP_SYS_ADMIN`。用 `SLURMRESTD_SECURITY=disable_unshare_sysv,disable_unshare_files` 關掉。
6. **JWT「代表其他使用者」呼叫被拒絕(`Rejecting thread config token`)**:Slurm 的 auth 框架永遠用「第一個載入的 auth plugin」(`AuthType` 對應的那個)處理這個授權,而 `auth/munge`(我們的 `AuthType`)完全不支援代理其他使用者、直接拒絕。修法是設定 `SLURM_JWT=daemon`(值本身無意義)這個環境變數 **只給 slurmrestd**:Slurm 啟動時若偵測到這個環境變數存在,會把**這個行程自己**的有效 `AuthType` 換成 `auth/jwt`(見原始碼 `src/interfaces/auth.c` 的 `auth_g_init()`),而 jwt plugin 本身不做這個檢查、什麼 token 都接受。其他 daemon(slurmd/slurmctld)沒有這個環境變數,完全不受影響,仍照常用 munge。
7. **`/partitions`、`/nodes` 端點回傳 TRES 查詢錯誤**:因為第 6 點的關係,slurmrestd 對外連線的有效身分變成 jwt,但它連 `slurmdbd`(查詢 TRES 定義用)時,`slurmdbd.conf` 沒開 `AuthAltTypes=auth/jwt`,slurmdbd 看不懂這個認證方式而報錯。修法是讓 `slurmdbd.conf.template` 也加上 `AuthAltTypes=auth/jwt` + 對應的 jwt key(見 `config/slurmdbd.conf.template`、`entrypoint.sh` 的 `setup_jwt_key` 呼叫)。

---

## 注意事項(僅供開發/測試用,非生產配置)

- `secrets/` 內的 munge.key、jwt_hs256.key 是本機隨機產生,已被 `.gitignore` 排除,**不要提交進版控**。
- `.env` 內的 DB 密碼是預設開發用密碼,正式環境請自行更換。
- `ProctrackType=proctrack/linuxproc`、`cgroup.conf` 內 `CgroupPlugin=disabled`,是因為容器內沒有做 cgroup delegation;不會做到真正的資源隔離,純粹是給 API 開發/測試用的邏輯叢集。
- `slurmrestd` 以 root 身分執行(`disable_user_check`),是為了能代表任意使用者呼叫 API(dev 用法)。這個原始碼編譯結果只有 `rest_auth/jwt`、`rest_auth/local`,沒有 `rest_auth/munge`,所以 `-a jwt` 是唯一可用的 REST 認證方式。
- **正式環境是 Slurm 23.02.6**,行為(尤其是 cgroup、slurmrestd 權限檢查)與這裡的 24.05.4 有明顯差異,不能直接套用這裡的設定 —— 見 `../slurm-cluster-23.02/` 這個對應 23.02.6 的獨立環境與其 README。
