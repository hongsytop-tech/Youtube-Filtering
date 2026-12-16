// Region/category popularity rankings via the YouTube Data API (public data).
// Uses a pool of Data API keys (YT_DATA_API_KEYS, comma/newline separated) with
// automatic rotation on quota exhaustion — falling back to the user's OAuth
// token when no keys are configured. Modes: categories / popular / popularMax /
// shorts / categoryRankings / categoryFeed. verify_jwt = false; user resolved from the Authorization header.
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const GOOGLE_CLIENT_ID = Deno.env.get("YT_GOOGLE_CLIENT_ID")!;
const GOOGLE_CLIENT_SECRET = Deno.env.get("YT_GOOGLE_CLIENT_SECRET")!;
const API_KEYS = (Deno.env.get("YT_DATA_API_KEYS") ?? "")
  .split(/[,\n]/)
  .map((s) => s.trim())
  .filter(Boolean);
const YT = "https://www.googleapis.com/youtube/v3";
const QUOTA_REASONS = [
  "quotaExceeded",
  "dailyLimitExceeded",
  "rateLimitExceeded",
  "userRateLimitExceeded",
];

function db(path: string, init: RequestInit): Promise<Response> {
  return fetch(`${SUPABASE_URL}/rest/v1/${path}`, {
    ...init,
    headers: {
      apikey: SERVICE_ROLE,
      Authorization: `Bearer ${SERVICE_ROLE}`,
      "Content-Type": "application/json",
      ...(init.headers ?? {}),
    },
  });
}

async function resolveUserId(authHeader: string): Promise<string | null> {
  const res = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
    headers: { Authorization: authHeader, apikey: SERVICE_ROLE },
  });
  if (!res.ok) return null;
  return (await res.json())?.id ?? null;
}

async function accessToken(refreshToken: string): Promise<string | null> {
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      client_id: GOOGLE_CLIENT_ID,
      client_secret: GOOGLE_CLIENT_SECRET,
      refresh_token: refreshToken,
      grant_type: "refresh_token",
    }),
  });
  if (!res.ok) return null;
  return (await res.json())?.access_token ?? null;
}

function durationSeconds(iso: string): number {
  const m = iso.match(/PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?/);
  if (!m) return 0;
  return (+(m[1] ?? 0)) * 3600 + (+(m[2] ?? 0)) * 60 + (+(m[3] ?? 0));
}

function parseItems(items: any[]): any[] {
  return items.map((v) => {
    const s = v.snippet ?? {};
    const st = v.statistics ?? {};
    const cd = v.contentDetails ?? {};
    const th = s.thumbnails ?? {};
    const secs = durationSeconds(cd.duration ?? "PT0S");
    return {
      videoId: v.id,
      title: s.title ?? "",
      channelId: s.channelId ?? "",
      channelTitle: s.channelTitle ?? "",
      categoryId: s.categoryId ?? "",
      publishedAt: s.publishedAt ?? null,
      durationSeconds: secs,
      isShort: secs > 0 && secs < 240, // short-form heuristic: <4min (no flag)
      viewCount: +(st.viewCount ?? 0),
      likeCount: +(st.likeCount ?? 0),
      commentCount: +(st.commentCount ?? 0),
      thumbnailUrl: th.medium?.url ?? th.high?.url ?? th.default?.url ?? "",
      // Language hints used by the max-collect "국내 영상만" filter.
      audioLanguage: s.defaultAudioLanguage ?? s.defaultLanguage ?? "",
    };
  });
}

// --- "국내 영상만" (local-only) filter ------------------------------------
// search.list?regionCode only means "viewable in that region", so a
// view-count search in KR is dominated by global mega-hits. We keep a video
// only when something actually ties it to the region.

/// Main language of each supported region (see lib/.../regions.dart).
const REGION_LANG: Record<string, string> = {
  KR: "ko", US: "en", JP: "ja", GB: "en", DE: "de", FR: "fr", IN: "hi",
  BR: "pt", CA: "en", AU: "en", MX: "es", ES: "es", IT: "it", RU: "ru",
  ID: "id", VN: "vi", TH: "th", TW: "zh", HK: "zh", SG: "en",
};

/// Scripts that are distinctive enough to identify the language from a
/// title. Latin-script languages have no entry and rely on the other signals.
const LANG_SCRIPT: Record<string, RegExp> = {
  ko: /[\uAC00-\uD7A3]/,
  ja: /[\u3040-\u30FF]/, // kana (kanji alone would also match Chinese)
  zh: /[\u4E00-\u9FFF]/,
  th: /[\u0E00-\u0E7F]/,
  ru: /[\u0400-\u04FF]/,
  hi: /[\u0900-\u097F]/,
  vi: /[ăâđêôơưạảấầẩẫậắằẳẵặẹẻẽếềểễệỉịọỏốồổỗộớờởỡợụủứừửữự]/i,
};

/// Country set on each channel (snippet.country; often unset). 1 unit / 50.
async function channelCountries(
  call: Caller,
  channelIds: string[],
): Promise<Map<string, string>> {
  const out = new Map<string, string>();
  const ids = [...new Set(channelIds.filter(Boolean))];
  for (let i = 0; i < ids.length; i += 50) {
    const data = await call(
      `channels?part=snippet&maxResults=50&id=${ids.slice(i, i + 50).join(",")}`,
    );
    for (const c of data.items ?? []) {
      out.set(c.id, String(c.snippet?.country ?? "").toUpperCase());
    }
  }
  return out;
}

/// Does anything tie this video to [region]? Any one signal is enough:
/// the channel's country, the video's declared audio/default language, or
/// (for distinctive scripts) its original title / channel name. Hydrated
/// titles are not localized (no hl), so a Hangul title means a Korean upload.
function isLocal(v: any, region: string, country: string | undefined): boolean {
  const lang = REGION_LANG[region];
  if (!lang) return true; // unknown region → don't filter
  if (country && country === region) return true;
  const declared = String(v.audioLanguage ?? "").toLowerCase().split(/[-_]/)[0];
  if (declared === lang) return true;
  const script = LANG_SCRIPT[lang];
  return !!script && script.test(`${v.title} ${v.channelTitle}`);
}

class AllKeysExhausted extends Error {}

/// A caller returns parsed JSON or throws. In key mode it rotates keys on quota
/// errors; in OAuth mode it uses the bearer token.
type Caller = (path: string) => Promise<any>;

/// Rough YouTube quota spent by one request (search = 100, others = 1).
type Meter = { units: number };
const unitCost = (path: string) => (path.startsWith("search") ? 100 : 1);

/// [dead] = indexes of keys already known to be out of quota. The app passes
/// back the set it learned on earlier calls (skipKeys) so a long, multi-call
/// collection goes straight to the next live key instead of re-probing
/// exhausted ones; this request's discoveries are returned in keyState.
function keyPoolCaller(
  keys: string[],
  dead: Set<number>,
  meter: Meter,
): Caller {
  let cursor = 0;
  const active = (): number | null => {
    for (let n = 0; n < keys.length; n++) {
      const idx = (cursor + n) % keys.length;
      if (!dead.has(idx)) {
        cursor = idx;
        return idx;
      }
    }
    return null;
  };
  return async (path: string) => {
    while (true) {
      const idx = active();
      if (idx === null) throw new AllKeysExhausted("all_keys_exhausted");
      const sep = path.includes("?") ? "&" : "?";
      const res = await fetch(`${YT}/${path}${sep}key=${keys[idx]}`);
      if (res.ok) {
        meter.units += unitCost(path);
        return await res.json();
      }
      const txt = await res.text();
      if (res.status === 403 && QUOTA_REASONS.some((r) => txt.includes(r))) {
        dead.add(idx);
        cursor = (idx + 1) % keys.length;
        continue; // rotate to next key
      }
      throw new Error(`yt ${res.status}: ${txt.slice(0, 200)}`);
    }
  };
}

function oauthCaller(token: string, meter: Meter): Caller {
  return async (path: string) => {
    const res = await fetch(`${YT}/${path}`, {
      headers: { Authorization: `Bearer ${token}` },
    });
    if (res.ok) {
      meter.units += unitCost(path);
      return await res.json();
    }
    const txt = await res.text();
    // Same signal as an exhausted key pool, so callers can stop gracefully.
    if (res.status === 403 && QUOTA_REASONS.some((r) => txt.includes(r))) {
      throw new AllKeysExhausted("oauth_quota_exhausted");
    }
    throw new Error(`yt ${res.status}: ${txt.slice(0, 200)}`);
  };
}

async function popular(
  call: Caller,
  region: string,
  categoryId: string,
  max: number,
  hl: string,
): Promise<any[]> {
  const out: any[] = [];
  let pageToken = "";
  let remaining = Math.max(1, Math.min(max, 200));
  while (remaining > 0) {
    const size = Math.min(50, remaining);
    const p = new URLSearchParams({
      part: "snippet,statistics,contentDetails",
      chart: "mostPopular",
      regionCode: region,
      maxResults: String(size),
      hl,
    });
    if (categoryId) p.set("videoCategoryId", categoryId);
    if (pageToken) p.set("pageToken", pageToken);
    const data = await call(`videos?${p}`);
    const items = data.items ?? [];
    if (items.length === 0) break;
    out.push(...parseItems(items));
    pageToken = data.nextPageToken ?? "";
    remaining -= items.length;
    if (!pageToken) break;
  }
  return out;
}

async function hydrate(call: Caller, ids: string[]): Promise<any[]> {
  const out: any[] = [];
  for (let i = 0; i < ids.length; i += 50) {
    const chunk = ids.slice(i, i + 50);
    const data = await call(
      `videos?part=snippet,statistics,contentDetails,topicDetails&maxResults=50&id=${chunk.join(",")}`,
    );
    out.push(...parseItems(data.items ?? []));
  }
  return out;
}

/// Page through search.list?order=viewCount for a given duration bucket,
/// collecting unique video ids. Used by the max-collect mode to top up a thin
/// mostPopular list. Shorts are kept out at the source by videoDuration.
async function searchByViews(
  call: Caller,
  region: string,
  categoryId: string,
  videoDuration: string, // "medium" (4–20m) | "long" (>20m)
  publishedAfter: string | null,
  need: number,
): Promise<string[]> {
  const ids: string[] = [];
  const seen = new Set<string>();
  let pageToken = "";
  let guard = 0;
  while (ids.length < need && guard < 6) {
    guard++;
    const p = new URLSearchParams({
      part: "id",
      type: "video",
      order: "viewCount",
      videoDuration,
      regionCode: region,
      maxResults: "50",
    });
    if (categoryId) p.set("videoCategoryId", categoryId);
    if (publishedAfter) p.set("publishedAfter", publishedAfter);
    // Bias toward the region's language (a hint, not a filter).
    const lang = REGION_LANG[region];
    if (lang) p.set("relevanceLanguage", lang);
    if (pageToken) p.set("pageToken", pageToken);
    const data = await call(`search?${p}`);
    for (const it of data.items ?? []) {
      const vid = it.id?.videoId;
      if (vid && !seen.has(vid)) {
        seen.add(vid);
        ids.push(vid);
      }
    }
    pageToken = data.nextPageToken ?? "";
    if (!pageToken) break;
  }
  return ids;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") return json({ error: "method" }, 405);

  const userId = await resolveUserId(req.headers.get("Authorization") ?? "");
  if (!userId) return json({ error: "unauthorized" }, 401);

  let body: Record<string, any>;
  try {
    body = await req.json();
  } catch {
    return json({ error: "bad json" }, 400);
  }

  // Build the API caller: prefer the key pool, else fall back to OAuth.
  const meter: Meter = { units: 0 };
  const deadKeys = new Set<number>(
    (Array.isArray(body.skipKeys) ? body.skipKeys : [])
      .map((n: unknown) => Number(n))
      .filter((n: number) => Number.isInteger(n) && n >= 0 && n < API_KEYS.length),
  );
  const keyState = () => ({ total: API_KEYS.length, dead: [...deadKeys] });
  let call: Caller;
  if (API_KEYS.length > 0) {
    call = keyPoolCaller(API_KEYS, deadKeys, meter);
  } else {
    const tokRes = await db(
      `google_tokens?user_id=eq.${userId}&select=refresh_token`,
      { method: "GET" },
    );
    const refresh = (await tokRes.json())?.[0]?.refresh_token;
    if (!refresh) {
      return json({
        error: "not_connected",
        detail: "YT_DATA_API_KEYS 시크릿을 등록하거나 YouTube를 연결하세요.",
      }, 400);
    }
    const token = await accessToken(refresh);
    if (!token) return json({ error: "token_refresh_failed" }, 400);
    call = oauthCaller(token, meter);
  }

  const mode = String(body.mode ?? "popular");
  const region = String(body.regionCode ?? "KR");
  const hl = String(body.hl ?? "ko_KR");
  const categoryId = String(body.categoryId ?? "");
  const max = Math.max(1, Math.min(Number(body.max) || 50, 200));

  try {
    if (mode === "categories") {
      const data = await call(
        `videoCategories?part=snippet&regionCode=${region}&hl=${hl}`,
      );
      const categories = (data.items ?? [])
        .filter((i: any) => i.snippet?.assignable)
        .map((i: any) => ({ id: i.id, title: i.snippet?.title ?? "" }))
        .sort((a: any, b: any) => a.title.localeCompare(b.title, "ko"));
      return json({ categories });
    }

    if (mode === "popular") {
      return json({ videos: await popular(call, region, categoryId, max, hl) });
    }

    // Maximum-collect (Shorts excluded): mostPopular curates only 5–15 videos
    // for narrow categories, so top it up with search.list?order=viewCount
    // (medium → long duration keeps Shorts out at the source), dedup, then a
    // final <=60s safety filter. Good for analysis where more is better.
    if (mode === "popularMax") {
      const within = body.publishedWithinDays;
      const days = (within === null || within === undefined || within === 0)
        ? null
        : Math.max(1, Math.min(3650, Number(within) || 90));
      const publishedAfter = days === null
        ? null
        : new Date(Date.now() - days * 86400000).toISOString().replace(
          /\.\d+Z$/,
          "Z",
        );
      const want = Math.max(1, Math.min(max, 200));
      // 국내 영상만 (default on): search backfill keeps only videos tied to the
      // region. The mostPopular seed is already YouTube's regional chart.
      const localOnly = body.localOnly !== false;
      let droppedForeign = 0;
      const byId = new Map<string, any>();
      // Why the list may come back short — returned as `warning` so a failed
      // backfill (e.g. quota) is visible instead of silently leaving only the
      // handful of curated chart videos.
      const notes: string[] = [];
      const describe = (e: unknown): string => {
        const t = String(e);
        if (t.includes("quotaExceeded") || t.includes("dailyLimitExceeded")) {
          return "YouTube API 일일 할당량 초과 (검색은 1회 100 units). " +
            "내일 다시 시도하거나 YT_DATA_API_KEYS에 키를 추가하세요.";
        }
        return t.slice(0, 160);
      };
      let fromChart = 0;
      let fromSearch = 0;
      // Every key (or the OAuth quota) ran out mid-way: stop and return what
      // was collected so far rather than failing the whole request.
      let exhausted = false;

      // 1) mostPopular (curated). Narrow categories may 404 → ignore & fill.
      try {
        for (const v of await popular(call, region, categoryId, want, hl)) {
          byId.set(v.videoId, v);
        }
        fromChart = byId.size;
      } catch (e) {
        if (e instanceof AllKeysExhausted) exhausted = true;
        // videoChartNotFound / notFound is normal for narrow categories →
        // rely on search backfill only. Anything else is worth reporting.
        const t = String(e);
        if (
          !exhausted && !t.includes("videoChartNotFound") &&
          !t.includes("notFound")
        ) {
          notes.push(`인기차트 실패: ${describe(e)}`);
        }
      }

      // 2) Backfill by view count, Shorts-free: medium (4–20m) then long (>20m).
      // Count only what survives the Shorts filter, since that's what the
      // user is short of.
      const usable = () =>
        [...byId.values()].filter((v) =>
          !(v.durationSeconds > 0 && v.durationSeconds < 240)
        ).length;
      for (const dur of ["medium", "long"]) {
        if (exhausted) break;
        const have = usable();
        if (have >= want) break;
        try {
          const ids = await searchByViews(
            call,
            region,
            categoryId,
            dur,
            publishedAfter,
            // Over-fetch when filtering: many top-viewed hits are foreign.
            (want - have) * (localOnly ? 4 : 2) + 10,
          );
          const fresh = ids.filter((id) => !byId.has(id));
          if (fresh.length > 0) {
            const hydrated = await hydrate(call, fresh);
            const countries = localOnly
              ? await channelCountries(call, hydrated.map((v) => v.channelId))
              : new Map<string, string>();
            for (const v of hydrated) {
              if (
                localOnly && !isLocal(v, region, countries.get(v.channelId))
              ) {
                droppedForeign++;
                continue;
              }
              byId.set(v.videoId, v);
              fromSearch++;
            }
          }
        } catch (e) {
          if (e instanceof AllKeysExhausted) {
            exhausted = true;
            break;
          }
          notes.push(`조회수 검색 보강(${dur}) 실패: ${describe(e)}`);
        }
      }

      // 3) Safety net: drop Shorts. The app flags anything under 4min (<240s)
      //    as a Short (RankVideo.isShort), and the mostPopular seed can carry
      //    61–239s clips that the duration-bucketed search never would, so
      //    match that threshold here. duration==0 is a live/upcoming video,
      //    so let it through.
      const list = [...byId.values()].filter(
        (v) => !(v.durationSeconds > 0 && v.durationSeconds < 240),
      );
      // 4) Rank by view count, cut to the requested count.
      list.sort((a, b) => b.viewCount - a.viewCount);
      const videos = list.slice(0, want);
      const resp: Record<string, unknown> = {
        videos,
        stats: { fromChart, fromSearch, droppedForeign, returned: videos.length },
        exhausted,
        unitsUsed: meter.units,
        keyState: keyState(),
      };
      if (exhausted) {
        notes.unshift(
          API_KEYS.length > 0
            ? `API 키 ${API_KEYS.length}개의 할당량을 모두 소진해 여기까지만 수집했습니다.`
            : "YouTube API 할당량을 소진해 여기까지만 수집했습니다.",
        );
      }
      if (notes.length > 0) {
        resp.warning = notes.join(" / ");
      } else if (videos.length < want) {
        resp.warning = `조건에 맞는 영상이 ${videos.length}개뿐입니다` +
          (localOnly && droppedForeign > 0
            ? ` (해외 영상 ${droppedForeign}개 제외됨)`
            : "") +
          (days !== null ? ` — 검색 기간(최근 ${days}일)을 늘려보세요.` : ".");
      }
      return json(resp);
    }

    if (mode === "shorts") {
      const days = Math.max(1, Math.min(Number(body.days) || 7, 90));
      // Short-form = <=4min (matches search.list?videoDuration=short).
      const maxDur = Math.max(15, Math.min(Number(body.maxDuration) || 240, 240));
      const publishedAfter = new Date(Date.now() - days * 86400000)
        .toISOString()
        .replace(/\.\d+Z$/, "Z");

      const searchIds = async (after: string | null): Promise<string[]> => {
        const ids: string[] = [];
        const seen = new Set<string>();
        let pageToken = "";
        let guard = 0;
        while (ids.length < max * 2 && guard < 6) {
          guard++;
          const p = new URLSearchParams({
            part: "id",
            type: "video",
            videoDuration: "short",
            order: "viewCount",
            regionCode: region,
            maxResults: "50",
          });
          if (after) p.set("publishedAfter", after);
          if (categoryId) p.set("videoCategoryId", categoryId);
          if (pageToken) p.set("pageToken", pageToken);
          const data = await call(`search?${p}`);
          for (const it of data.items ?? []) {
            const vid = it.id?.videoId;
            if (vid && !seen.has(vid)) {
              seen.add(vid);
              ids.push(vid);
            }
          }
          pageToken = data.nextPageToken ?? "";
          if (!pageToken) break;
        }
        return ids;
      };

      let ids = await searchIds(publishedAfter);
      let fellBack = false;
      if (ids.length === 0) {
        // Nothing in the recent window → retry without the date filter.
        ids = await searchIds(null);
        fellBack = true;
      }
      const hydrated = await hydrate(call, ids);
      const shorts = hydrated
        .filter((v) => v.durationSeconds > 0 && v.durationSeconds <= maxDur)
        .sort((a, b) => b.viewCount - a.viewCount)
        .slice(0, max);
      if (shorts.length === 0) {
        return json({
          videos: [],
          detail: `검색 ${ids.length}건 / 후보 ${hydrated.length}건 / ` +
            `${maxDur}초이하 0건${fellBack ? " (기간무시 재시도)" : ""}`,
        });
      }
      return json({ videos: shorts });
    }

    // 인기 피드: every assignable category's mostPopular chart in one call,
    // deduped, each video tagged with its category. Cheap (~1 unit per
    // category per 50 videos), so the app can rebuild the feed on demand.
    if (mode === "categoryFeed") {
      const perCat = Math.max(1, Math.min(Number(body.perCategory) || 50, 200));
      const catData = await call(
        `videoCategories?part=snippet&regionCode=${region}&hl=${hl}`,
      );
      const cats = (catData.items ?? [])
        .filter((i: any) => i.snippet?.assignable)
        .map((i: any) => ({ id: String(i.id), name: i.snippet?.title ?? "" }));
      const byId = new Map<string, any>();
      const categories: any[] = [];
      for (const c of cats) {
        let vids: any[] = [];
        try {
          vids = await popular(call, region, c.id, perCat, hl);
        } catch (e) {
          if (e instanceof AllKeysExhausted) throw e;
          continue; // videoChartNotFound: this category has no chart here
        }
        if (vids.length === 0) continue;
        categories.push({ id: c.id, name: c.name, count: vids.length });
        vids.forEach((v, i) => {
          if (byId.has(v.videoId)) return;
          // Chart position within its category (1 = top).
          byId.set(v.videoId, { ...v, chartRank: i + 1, chartCategoryId: c.id });
        });
      }
      return json({
        region,
        fetchedAt: new Date().toISOString(),
        categories,
        videos: [...byId.values()],
      });
    }

    if (mode === "categoryRankings") {
      const perCat = Math.max(1, Math.min(Number(body.perCategory) || 15, 50));
      const catData = await call(
        `videoCategories?part=snippet&regionCode=${region}&hl=${hl}`,
      );
      const cats = (catData.items ?? [])
        .filter((i: any) => i.snippet?.assignable)
        .map((i: any) => ({ id: i.id, name: i.snippet?.title ?? "" }));
      const rankings: any[] = [];
      for (const c of cats) {
        let vids: any[] = [];
        try {
          vids = await popular(call, region, c.id, perCat, hl);
        } catch (e) {
          if (e instanceof AllKeysExhausted) throw e;
          continue; // e.g. videoChartNotFound for this category
        }
        if (vids.length === 0) continue;
        const views = vids.map((v) => v.viewCount);
        const eng = vids.map((v) =>
          v.viewCount ? (v.likeCount + v.commentCount) / v.viewCount : 0
        );
        const top = vids.reduce((a, b) => (b.viewCount > a.viewCount ? b : a));
        rankings.push({
          categoryId: c.id,
          categoryName: c.name,
          videoCount: vids.length,
          totalViews: views.reduce((a, b) => a + b, 0),
          avgViews: Math.round(views.reduce((a, b) => a + b, 0) / vids.length),
          avgLikes: Math.round(
            vids.reduce((a, b) => a + b.likeCount, 0) / vids.length,
          ),
          avgComments: Math.round(
            vids.reduce((a, b) => a + b.commentCount, 0) / vids.length,
          ),
          avgEngagement: eng.reduce((a, b) => a + b, 0) / vids.length,
          topTitle: top.title,
          topUrl: `https://www.youtube.com/watch?v=${top.videoId}`,
        });
      }
      rankings.sort((a, b) => b.totalViews - a.totalViews);
      return json({ rankings });
    }

    return json({ error: "bad_mode" }, 400);
  } catch (e) {
    if (e instanceof AllKeysExhausted) {
      return json({
        error: "quota_exhausted",
        detail: "API 할당량이 모두 소진되었습니다. 내일(태평양 시간 자정) 초기화되거나 " +
          "YT_DATA_API_KEYS에 키를 추가하세요.",
        keyState: keyState(),
      }, 429);
    }
    return json({ error: "ranking_failed", detail: String(e) }, 500);
  }
});
