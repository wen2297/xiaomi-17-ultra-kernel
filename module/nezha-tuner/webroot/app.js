(() => {
  const CFG_FILE = "/data/adb/nezha_tuner/config.env";
  const STATUS_FILE = "/data/adb/nezha_tuner/status.log";
  const FIFO_PATH = "/data/adb/nezha_tuner/events.fifo";

  const CHECKBOX_KEYS = [
    "TOUCH_WET",
    "DISP_HBM",
    "DISP_CABC",
    "DISP_DC",
    "CHARGE_BYPASS",
    "CHT_TUNE",
    "TW_APP_OPT",
    "TW_DOZE_WHITELIST",
    "GAME_AUTO_BYPASS",
    "IO_SCHED_ADIOS"
  ];
  const SELECT_ALLOWLIST = {
    MODE: ["auto", "game", "daily", "weak_signal", "crowded"],
    DAILY_NET_PROFILE: ["bbr3_fq", "cubic_fq_codel"],
    NET_RESCUE: ["auto", "weak_signal", "crowded"],
    ZRAM_ALGO: ["lz4", "lzo-rle", "zstd", "stock"],
    TOUCH_RATE: ["auto", "300", "eco"],
    TOUCH_EDGE: ["0", "1", "2", "3"],
    FOCUS_RING_MODE: ["off", "scroll", "volume", "brightness"],
    CHARGE_LIMIT: ["0", "80", "85", "90"]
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

  function setPill(id, supported, okText, naText) {
    const el = document.getElementById(id);
    if (!el) return;
    el.textContent = supported ? okText : naText;
    el.className = "pill " + (supported ? "ok" : "na");
  }

  function renderStatus(st) {
    const setText = (id, val) => {
      const el = document.getElementById(id);
      if (el) el.textContent = val || "--";
    };

    const tempStr = st.batt_temp_c ? `${st.batt_temp_c} °C (${st.batt_cap || "--"}%)` : "-- °C";
    setText("st-temp", tempStr);
    const effQdisc = st.active_qdisc || st.default_qdisc || "--";
    setText("st-tcp", `${st.tcp_cong || "--"} / ${effQdisc} · PS:${st.wifi_powersave || "n/a"}`);
    setText("st-profile", `${st.active_profile || "--"} (${st.thermal_state || "normal"}) · min:${st.core_min_cpus || "--"}`);
    setText("st-io", `${st.io_sched || "--"} (${st.adios_read_node || "n/a"})`);
    setText("st-ufs", st.ufs_path && st.ufs_path !== "unsupported"
      ? `${st.ufs_path.replace("/sys/devices/platform/", "")} (h8=${st.ufs_auto_hibern8 || "n/a"})`
      : "未偵測到 UFS 節點");
    const guardStr = st.boot_guard === "0" ? "正常(0/2)" : `計數(${st.boot_guard || "?"}/2)`;
    setText("st-ring-guard", `${st.focus_ring_state || "n/a"} · ${guardStr}`);

    const iface = st.active_iface || "n/a";
    const mobile = /^(rmnet|ccmni)/.test(iface);
    setText("st-net", `${iface} · ${st.net_algo || "--"} · KA:${st.cht_keepalive || "--"}s`);
    setPill("tag-iface", iface !== "n/a", mobile ? `行動網路 ${iface}` : `Wi-Fi/其他 ${iface}`, "未偵測到網卡");
    const chtDesc = document.getElementById("desc-cht");
    if (chtDesc) {
      chtDesc.textContent = st.cht_tune === "1"
        ? `已啟用：keepalive ${st.cht_keepalive || "--"}s、MTU probing；僅作用於 ${iface}，不動 IMS`
        : "已停用：維持系統預設 keepalive 與 MTU probing；僅作用於目前預設網卡，不動 IMS";
    }

    const bbrAlgo = st.bbr_algo || "bbr";
    const dailyProf = st.daily_net_profile || "bbr3_fq";
    const dailyLabel = dailyProf === "cubic_fq_codel" ? "cubic+fq_codel" : `${bbrAlgo}+fq`;
    const optDailyBbr = document.getElementById("opt-daily-bbr");
    if (optDailyBbr) {
      optDailyBbr.textContent = `${bbrAlgo}+fq（預設）`;
    }
    const dailyDesc = document.getElementById("desc-daily-net");
    if (dailyDesc) {
      dailyDesc.textContent = `預設 ${bbrAlgo}+fq（已偵測核心支援 ${bbrAlgo}），維持 Wi-Fi 省電不增加待機耗電`;
    }
    const netDesc = document.getElementById("desc-net-rescue");
    if (netDesc) {
      netDesc.textContent = `日常 ${dailyLabel}、遊戲 ${bbrAlgo}+fq（已偵測核心支援 ${bbrAlgo}）；可手動切救援檔`;
    }
    const optCrowded = document.getElementById("opt-crowded");
    if (optCrowded) {
      optCrowded.textContent = `擁擠場域 (${bbrAlgo}+CAKE)`;
    }

    const zramAct = st.zram_active_algo || "n/a";
    const zramInit = st.zram_init_status || "n/a";
    const zramOk = zramAct !== "n/a";
    setPill("tag-zram", zramOk, `ZRAM: ${zramAct}`, "ZRAM 未偵測");
    const zramDesc = document.getElementById("desc-zram");
    if (zramDesc) {
      zramDesc.textContent = `僅於 post-fs-data 且 disksize=0 時安全切換，絕不 swapoff（上次開機：${zramInit}）`;
    }

    const pstoreDetected = st.pstore_crash === "detected";
    setPill("st-pstore", !pstoreDetected, "pstore 正常", "⚠ 偵測到上次當機日誌");

    setText(
      "st-meta",
      `ROM: ${st.rom_type || "--"} · idle: ${st.cpuidle_gov || "--"} · MGLRU: ${st.mglru_min_ttl_ms || "--"}ms · RFS: ${st.rfs_entries || "--"} · 觸控: ${st.touch_owner || "--"}`
    );

    const dispOk = st.mi_disp_support === "supported";
    setPill("tag-disp", dispOk, "已支援", "節點不支援");
    ["cfg-DISP_HBM", "cfg-DISP_CABC", "cfg-DISP_DC"].forEach((id) => {
      const el = document.getElementById(id);
      if (el) el.disabled = !dispOk;
    });

    const ringOk = st.focus_ring_state === "detected";
    setPill("tag-ring", ringOk, "已偵測 " + (st.focus_ring_event && st.focus_ring_event !== "n/a" ? st.focus_ring_event.replace("/dev/input/", "") : ""), "無變焦環硬體");
    const ringSel = document.getElementById("cfg-FOCUS_RING_MODE");
    if (ringSel) ringSel.disabled = !ringOk;

    const chgOk = st.charge_control && st.charge_control !== "unsupported";
    const CHG_LABELS = {
      mca_charge_enable: "MCA 真旁路 (charge_enable)",
      mca_input_suspend: "MCA 真旁路 (input_suspend)",
      input_suspend: "input_suspend",
      charge_control_limit: "charge_control_limit",
      charging_enabled: "charging_enabled"
    };
    setPill("tag-charge", chgOk, CHG_LABELS[st.charge_control] || st.charge_control || "已支援", "節點不支援");
    window.__nezhaChgLabel = CHG_LABELS[st.charge_control] || "--";
    const gab = document.getElementById("cfg-GAME_AUTO_BYPASS");
    if (gab) gab.disabled = !chgOk;
    const chgLim = document.getElementById("cfg-CHARGE_LIMIT");
    const chgByp = document.getElementById("cfg-CHARGE_BYPASS");
    if (chgLim) chgLim.disabled = !chgOk;
    if (chgByp) chgByp.disabled = !chgOk;
  }

  function fmtCurrent(raw) {
    const ua = parseInt(raw, 10);
    if (isNaN(ua)) return "--";
    if (ua === 0) return "旁路直供 (0 mA)";
    const absUa = Math.abs(ua);
    const mag = absUa < 1000 ? "<1" : String(Math.round(absUa / 1000));
    if (ua < 0) return `充電中 (+${mag} mA)`;
    return `放電中 (-${mag} mA)`;
  }

  async function loadCurrent() {
    try {
      const raw = (await ksuExec("cat /sys/class/power_supply/battery/current_now 2>/dev/null || true")).trim();
      const el = document.getElementById("st-current");
      if (el) el.textContent = `${fmtCurrent(raw)} · ${window.__nezhaChgLabel || "--"}`;
    } catch (e) { /* ignore */ }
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
      loadCurrent();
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
      `if [ -p "${FIFO_PATH}" ]; then timeout 1 sh -c 'printf "RELOAD\\n" > "${FIFO_PATH}"' 2>/dev/null || true; echo RELOADED; else echo NO_DAEMON; fi`
    ].join(" && ");

    try {
      const out = (await ksuExec(cmd)).trim();
      if (out.includes("NO_DAEMON")) {
        showToast("設定已儲存，但守護進程未執行");
      } else {
        showToast("設定已儲存並即時生效");
      }
      setTimeout(loadAll, 400);
    } catch (e) {
      showToast("寫入失敗：" + e.message);
    }
  }

  document.addEventListener("DOMContentLoaded", () => {
    CHECKBOX_KEYS.concat(SELECT_KEYS).forEach((k) => {
      const el = document.getElementById("cfg-" + k);
      if (el) el.addEventListener("change", saveConfig);
    });
    const refreshBtn = document.getElementById("btn-refresh");
    if (refreshBtn) refreshBtn.addEventListener("click", () => {
      loadAll();
      showToast("狀態已更新");
    });
    loadAll();
    setInterval(() => {
      if (!document.hidden) loadCurrent();
    }, 5000);
  });
})();
