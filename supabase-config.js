// ============================================================================
// Supabase 前端公開連線設定（Order Hub）
// ============================================================================
// 請至 Supabase Dashboard -> Project Settings -> API 取得以下兩項並填入：
// 1. Project URL（例如 https://xxxxxxxxxxxx.supabase.co）
// 2. Publishable / anon public key（公開前端金鑰，配合 RLS 使用安全無虞）
//
// ⚠️ 注意：絕對「不要」把 service_role / secret key 填在這裡！
// ============================================================================
window.ORDER_HUB_SUPABASE_CONFIG = {
  url: 'https://ykbwhnypgekazkjqqudm.supabase.co/rest/v1/',
  anonKey: 'sb_publishable_QWW9biftUYZbMJReqc-Rng_Uw5HRRgp'
};
