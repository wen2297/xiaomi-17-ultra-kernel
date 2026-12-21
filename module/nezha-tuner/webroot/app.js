(() => {
  const CFG_FILE = "/data/adb/nezha_tuner/config.env";
  const STATUS_FILE = "/data/adb/nezha_tuner/status.log";
  const TUNER_BIN = "/data/adb/modules/nezha_tuner/nezha-tunerd.sh";

  const CHECKBOX_KEYS = [
    "TOUCH_WET",
    "DISP_HBM",
    "DISP_CABC",
    "DISP_DC",
    "RING_CAMERA_RELEASE",
    "CHT_TUNE",
    "IO_SCHED_ADIOS"
  ];
  const SELECT_ALLOWLIST = {
    TOUCH_RATE: ["auto", "300", "eco"],
    TOUCH_EDGE: ["0", "1", "2", "3"],
    FOCUS_RING_MODE: ["off", "scroll", "volume", "brightness"],
    DAILY_NET_PROFILE: ["bbr3_fq", "cubic_fq_codel", "stock"],
    ZRAM_ALGO: ["lz4", "lzo-rle", "zstd", "stock"]
  };
  const SELECT_KEYS = Object.keys(SELECT_ALLOWLIST);

  let toastTimer = null;

  function showToast(msg) {
    const el = document.getElementById("toast");
    if (!el) return;
    el.textContent = msg;
    el.classList.add("show");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove("show"), 2000);
  }

  function ksuExec(cmd) {
    return new Promise((resolve, reject) => {
      if (typeof window.ksu === "undefined" || typeof window.ksu.exec !== "function") {
        reject(new Error("KernelSU WebUI bridge unavailable"));
        return;
      }
      const cbName = "__nezha_cb_" + Date.now() + "_" + Math.floor(Math.random() * 100000);
      window[cbName] = (errno, stdout, stderr) => {
        delete window[cbName];
        if (errno === 0) {
          resolve(stdout || "");
        } else {
          reject(new Error(stderr || "exec failed (" + errno + ")"));
        }
      };
      try {
        window.ksu.exec(cmd, "{}", cbName);
      } catch (e) {
        delete window[cbName];
        reject(e);
      }
    });
  }

  function parseKV(text) {
    const map = {};
    (text || "").split(/\r?\n/).forEach((line) => {
      const idx = line.indexOf("=");
      if (idx > 0) {
        const k = line.slice(0, idx).trim();
        const v = line.slice(idx + 1).trim();
        if (k && !k.startsWith("#")) map[k] = v;
      }
    });
    return map;
  }

  function setPill(id, ok, okText, naText) {
    const el = document.getElementById(id);
    if (!el) return;
    el.textContent = ok ? okText : naText;
    el.className = "pill " + (ok ? "ok" : "na");
  }

  function renderStatus(st) {
    const setText = (id, val) => {
      const el = document.getElementById(id);
      if (el) el.textContent = val || "--";
    };

    const iface = st.active_iface || "n/a";
    const effQdisc = st.active_qdisc || st.default_qdisc || "--";
    setText("st-net", `${iface} · ${st.tcp_cong || "--"}+${effQdisc}`);
    setPill("tag-iface", iface !== "n/a", /^(rmnet|ccmni)/.test(iface) ? `行動網路 ${iface}` : `Wi-Fi/其他 ${iface}`, "未偵測到網卡");

    const adiosVer = st.adios_version && st.adios_version !== "n/a" ? `v${st.adios_version}` : (st.adios_read_node || "n/a");
    setText("st-io", `${st.io_sched || "--"} (${adiosVer})`);

    const zramAct = st.zram_active_algo || "n/a";
    const zramInit = st.zram_init_status || "n/a";
    setText("st-zram", `${zramAct} · ${zramInit}`);
    setPill("tag-zram", zramAct !== "n/a", `目前: ${zramAct}`, "未偵測");

    const dispOk = st.mi_disp_support === "supported";
    setText("st-hw", `${st.touch_owner || "--"} · ${dispOk ? "mi_disp 已支援" : "mi_disp 不支援"}`);
    setPill("tag-disp", dispOk, "已支援", "節點不支援");
    ["cfg-DISP_HBM", "cfg-DISP_CABC", "cfg-DISP_DC"].forEach((id) => {
      const el = document.getElementById(id);
      if (el) el.disabled = !dispOk;
    });

    const ringOk = st.focus_ring_state === "detected";
    const ringEv = st.focus_ring_event && st.focus_ring_event !== "n/a"
      ? st.focus_ring_event.replace("/dev/input/", "")
      : "";
    setText("st-ring", `${st.focus_ring_state || "n/a"} · ${st.ring_watcher || "stopped"}`);
    setPill("tag-ring", ringOk, ringEv ? `已偵測 ${ringEv}` : "已偵測", "無變焦環硬體");
    ["cfg-FOCUS_RING_MODE", "cfg-RING_CAMERA_RELEASE"].forEach((id) => {
      const el = document.getElementById(id);
      if (el) el.disabled = !ringOk;
    });

    const guardStr = st.boot_guard === "0" ? "正常 (0/2)" : `計數 (${st.boot_guard || "?"}/2)`;
    setText("st-guard", guardStr);

    const pstoreDetected = st.pstore_crash === "detected";
    setPill("st-pstore", !pstoreDetected, "pstore 正常", "⚠ 偵測到上次當機日誌");

    const bbrAlgo = st.bbr_algo || "bbr";
    const optDailyBbr = document.getElementById("opt-daily-bbr");
    if (optDailyBbr) {
      optDailyBbr.textContent = `${bbrAlgo}+fq（預設）`;
    }
    const dailyDesc = document.getElementById("desc-daily-net");
    if (dailyDesc) {
      dailyDesc.textContent = `一次性套用 TCP 擁塞控制與 ${iface} qdisc（偵測核心支援 ${bbrAlgo}，不動 IMS）`;
    }
    const chtDesc = document.getElementById("desc-cht");
    if (chtDesc) {
      chtDesc.textContent = st.cht_tune === "1"
        ? `已啟用：keepalive ${st.cht_keepalive || "--"}s、MTU probing、ECN=2、slow_start=0`
        : "已停用：維持系統原始 keepalive 與 MTU probing";
    }
    const zramDesc = document.getElementById("desc-zram");
    if (zramDesc) {
      zramDesc.textContent = `需重開機且於系統掛載前寫入（上次紀錄：${zramInit}，絕不 swapoff）`;
    }

    setText(
      "st-meta",
      `更新: ${st.updated || "--"} · KA: ${st.cht_keepalive || "--"}s · BBR: ${bbrAlgo} · v${st.version || "2.3.0"}`
    );
  }

  function renderConfig(cfg) {
    CHECKBOX_KEYS.forEach((k) => {
      const el = document.getElementById("cfg-" + k);
      if (el) el.checked = cfg[k] === "1";
    });
    SELECT_KEYS.forEach((k) => {
      const el = document.getElementById("cfg-" + k);
      if (el && cfg[k] !== undefined && SELECT_ALLOWLIST[k].includes(cfg[k])) {
        el.value = cfg[k];
      }
    });
  }

  async function loadAll() {
    try {
      const [stRaw, cfgRaw] = await Promise.all([
        ksuExec(`cat "${STATUS_FILE}" 2>/dev/null || true`),
        ksuExec(`cat "${CFG_FILE}" 2>/dev/null || true`)
      ]);
      renderStatus(parseKV(stRaw));
      renderConfig(parseKV(cfgRaw));
    } catch (e) {
      showToast("請於 KernelSU Manager WebUI 開啟");
    }
  }

  async function saveConfig() {
    const args = [];
    for (const k of SELECT_KEYS) {
      const el = document.getElementById("cfg-" + k);
      if (!el) continue;
      const val = String(el.value);
      if (!SELECT_ALLOWLIST[k].includes(val)) {
        showToast(`無效設定值：${k}`);
        return;
      }
      args.push(`'${k}=${val}'`);
    }
    for (const k of CHECKBOX_KEYS) {
      const el = document.getElementById("cfg-" + k);
      if (!el) continue;
      const val = el.checked ? "1" : "0";
      args.push(`'${k}=${val}'`);
    }

    const cmd = [
      "mkdir -p /data/adb/nezha_tuner",
      `printf '%s\\n' ${args.join(" ")} > "${CFG_FILE}"`,
      `/system/bin/sh "${TUNER_BIN}" --apply`
    ].join(" && ");

    try {
      await ksuExec(cmd);
      showToast("設定已儲存並立即套用");
      setTimeout(loadAll, 200);
    } catch (e) {
      showToast("套用失敗：" + e.message);
    }
  }

  document.addEventListener("DOMContentLoaded", () => {
    CHECKBOX_KEYS.concat(SELECT_KEYS).forEach((k) => {
      const el = document.getElementById("cfg-" + k);
      if (el) el.addEventListener("change", saveConfig);
    });
    const refreshBtn = document.getElementById("btn-refresh");
    if (refreshBtn) {
      refreshBtn.addEventListener("click", () => {
        loadAll();
        showToast("狀態已更新");
      });
    }
    loadAll();
  });
})();
