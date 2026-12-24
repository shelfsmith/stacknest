// SPDX-License-Identifier: MIT
// ペアリングの鍵を確かめてから保存する。入口は 3 つ（起動のときの #token=・開いたままのタブの
// hashchange・ペアリングの画面の手入力）で、どれも acceptPairingToken を通る。
// 画面の部品（確認中・切り替えの確かめ・もう一度）は呼び出し側（app.js）が ui として渡す。
// 確かめの間は createPairingGate で route() を止める（元の鍵での取得が新しい鍵の画面に混ざらないように）。

import { deviceToken, saveDeviceToken } from "./api.js";
import { resetSession } from "./session-reset.js";
import { t } from "./i18n.js";

const TIERS = new Set(["read", "edit", "admin"]);

/// 候補の鍵で GET /api/v1/me を呼んで確かめる（api() を通さない。401 で今の鍵を片付けないため）。
/// 有効 = 200 で tier が read・edit・admin のどれか。401 は rejected、403 は refused
/// （鍵の良し悪しとは限らない。接続の受け付け方や、鍵の範囲で断られたとき）。
/// ほか（429・5xx・tier が無い・本文が読めない・時間切れ・通信の失敗）は unreachable。
export async function checkPairingToken(token, { fetchImpl = globalThis.fetch, timeoutMs = 10000 } = {}) {
    const controller = typeof AbortController === "function" ? new AbortController() : null;
    let timer = null;
    const timeout = new Promise((resolve) => {
        timer = setTimeout(() => {
            try { controller?.abort(); } catch {}
            resolve({ status: "unreachable" });
        }, timeoutMs);
    });
    const attempt = (async () => {
        try {
            const res = await fetchImpl("/api/v1/me", {
                method: "GET",
                headers: { Authorization: `Bearer ${token}` },
                cache: "no-store",
                signal: controller?.signal,
            });
            if (res.status === 401) return { status: "rejected" };
            if (res.status === 403) return { status: "refused" };
            if (res.status !== 200) return { status: "unreachable" };
            const body = await res.json();
            const tier = body && typeof body === "object" ? body.tier : null;
            if (typeof tier === "string" && TIERS.has(tier)) return { status: "valid", tier };
            return { status: "unreachable" };
        } catch {
            return { status: "unreachable" };
        }
    })();
    try {
        // The race also covers a fetch that ignores the abort signal.
        return await Promise.race([attempt, timeout]);
    } finally {
        clearTimeout(timer);
    }
}

/// 確かめの結果から次の動きを決める。
export function decidePairing(savedToken, candidate, result) {
    switch (result?.status) {
        case "valid": return (!savedToken || savedToken === candidate) ? "save" : "confirm";
        case "rejected": return "reject";
        case "refused": return "refused";
        default: return "retry";
    }
}

/// hash の token= を取り出す。読めない（復号の失敗・空）ときは null。
export function extractPairingToken(hash) {
    const m = String(hash || "").match(/[#&]token=([^&]*)/);
    if (!m) return null;
    try {
        const token = decodeURIComponent(m[1]);
        return token ? token : null;
    } catch {
        return null;
    }
}

/// hash に token= があるか（読めないものも含む。URL から消すかどうかの判定に使う）。
export function hasPairingToken(hash) {
    return /[#&]token=/.test(String(hash || ""));
}

/// tier の表示名。
export function tierLabel(tier) {
    switch (tier) {
        case "read": return t("読むだけ");
        case "edit": return t("編集");
        case "admin": return t("管理");
        default: return String(tier ?? "");
    }
}

/// 候補の鍵を確かめてから保存する入口。
/// ui: { showChecking(), showConfirm(tier) -> Promise<boolean>, showRetry(message) -> Promise<boolean|void>, toast(msg) }
/// showRetry が false で終わったら（画面を離れた・やめた）候補を捨てて終える。
/// 戻り値: "saved" | "switched" | "cancelled" | "rejected" | "refused" | "unreachable" | "abandoned"
/// （"switched" のときは読み直しを始めているので、呼び出し側は route() を呼ばないこと）。
/// deps: source（"link" | "manual"。手入力なら断られたときの文言を変える）と、試験用の fetchImpl・timeoutMs・reset。
export async function acceptPairingToken(token, ui, deps = {}) {
    const { fetchImpl, timeoutMs, reset = resetSession, source = "link" } = deps;
    // The candidate lives only in this local variable until it is saved.
    let candidate = token;
    for (;;) {
        ui.showChecking();
        const result = await checkPairingToken(candidate, {
            ...(fetchImpl ? { fetchImpl } : {}),
            ...(timeoutMs ? { timeoutMs } : {}),
        });
        const saved = deviceToken() || null;
        const decision = decidePairing(saved, candidate, result);
        switch (decision) {
            case "save":
                if (saved !== candidate) saveDeviceToken(candidate);
                location.replace("#/libraries");
                return "saved";
            case "confirm": {
                const ok = await ui.showConfirm(result.tier);
                if (!ok) {
                    location.replace("#/libraries");
                    return "cancelled";
                }
                // Keep the old device token through the reset and overwrite it right after, so
                // other tabs see one change from the old token to the new one.
                await reset({ reload: false, navigate: "#/libraries", keepDeviceToken: true });
                // No awaits between here and the reload.
                saveDeviceToken(candidate);
                // An overlapping reset that was already running may have navigated elsewhere.
                location.replace("#/libraries");
                location.reload();
                return "switched";
            }
            case "reject":
                ui.toast(source === "manual"
                    ? t("トークンが正しくありません")
                    : t("このペアリングのリンクは使えません"));
                return "rejected";
            case "refused":
            case "retry": {
                const refused = decision === "refused";
                const message = refused ? t("サーバに断られました") : t("サーバに接続できません");
                if (saved) {
                    ui.toast(message);
                    return refused ? "refused" : "unreachable";
                }
                if ((await ui.showRetry(message)) === false) {
                    candidate = null;
                    return "abandoned";
                }
                break;   // もう一度確かめる
            }
            default:
                throw new Error(`unknown pairing decision: ${decision}`);
        }
    }
}

/// 確かめの間は route() を止める門。止めている間の route() は覚えておき、終わったら 1 回だけ呼ぶ。
/// routeAfter: 終わったら必ず 1 回 route() を呼ぶ（起動と hashchange の入口。URL を消した後の hash が
/// 保存の行き先と同じで hashchange が起きないため）。
/// 確かめが "switched" で終わったら読み直しまで route() を止めたままにする。
export function createPairingGate(routeImpl) {
    let pending = false;
    let deferred = false;
    let reloading = false;
    return {
        get pending() { return pending; },
        route() {
            if (pending || reloading) { deferred = true; return undefined; }
            return routeImpl();
        },
        async hold(fn, { routeAfter = false } = {}) {
            if (pending || reloading) return null;
            pending = true;
            deferred = false;
            let result = null;
            try {
                result = await fn();
                return result;
            } finally {
                pending = false;
                if (result === "switched") {
                    reloading = true;
                } else if (routeAfter || deferred) {
                    deferred = false;
                    routeImpl();
                }
            }
        },
    };
}
