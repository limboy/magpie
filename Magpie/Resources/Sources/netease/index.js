var EAPI_KEY = "e82ckenh8dichen8";
var USER_AGENT = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

function buildCookieHeader() {
  var base = "os=pc; appver=3.0.18.203152; channel=netease";
  var raw = (host.setting("cookie") || "").trim();
  if (!raw) return base;
  if (raw.indexOf("MUSIC_U=") >= 0) {
    return base + "; " + raw;
  }
  return base + "; MUSIC_U=" + raw;
}

function hasUserCookie() {
  return (host.setting("cookie") || "").trim().length > 0;
}

function eapiEncrypt(apiPath, payload) {
  var text = JSON.stringify(payload);
  var message = "nobody" + apiPath + "use" + text + "md5forencrypt";
  var digest = host.crypto.md5(message);
  var data = apiPath + "-36cd479b6b5-" + text + "-36cd479b6b5-" + digest;
  return host.crypto.aes128EcbEncryptHex(data, EAPI_KEY);
}

async function eapiPost(apiPath, payload) {
  var endpoint = "https://interface3.music.163.com" + apiPath.replace(/^\/api\//, "/eapi/");
  var bodyObj = Object.assign({}, payload, {
    e_r: false,
    header: JSON.stringify({
      os: "pc",
      appver: "3.0.18.203152",
      channel: "netease"
    })
  });
  var encrypted = eapiEncrypt(apiPath, bodyObj);
  var res = await fetch(endpoint, {
    method: "POST",
    headers: {
      "Content-Type": "application/x-www-form-urlencoded",
      "Referer": "https://music.163.com/",
      "User-Agent": USER_AGENT,
      "Cookie": buildCookieHeader()
    },
    body: "params=" + encodeURIComponent(encrypted)
  });
  if (!res.ok) throw new Error("NetEase HTTP " + res.status);
  return await res.json();
}

function normalizeArtwork(picUrl) {
  if (!picUrl) return null;
  var httpsUrl = String(picUrl).replace(/^http:\/\//i, "https://");
  return httpsUrl.indexOf("?") >= 0 ? httpsUrl : httpsUrl + "?param=600y600";
}

function mapSong(song) {
  var artists = song.ar || song.artists || [];
  var album = song.al || song.album || {};
  var durationMs = Number(song.dt || song.duration || 0);
  var isVipOnly = !hasUserCookie() && (song.fee === 1 || song.fee === 4);
  return {
    id: String(song.id),
    title: String(song.name || ""),
    artist: artists.map(function(a) { return a && a.name ? a.name : ""; }).filter(Boolean).join(", "),
    album: String(album.name || ""),
    durationMs: durationMs,
    artworkUrl: normalizeArtwork(album.picUrl),
    pageUrl: "https://music.163.com/#/song?id=" + encodeURIComponent(String(song.id)),
    isPreview: isVipOnly
  };
}

export async function search(params) {
  var query = (params.query || "").trim();
  if (!query) return { tracks: [] };

  var songs = [];
  try {
    var body = await eapiPost("/api/cloudsearch/pc", {
      s: query,
      type: 1,
      limit: 10,
      offset: 0,
      total: true
    });
    songs = (body && body.result && body.result.songs) || [];
  } catch (_) {}

  if (!songs.length) {
    var url = new URL("https://music.163.com/api/search/get/web");
    url.searchParams.set("s", query);
    url.searchParams.set("type", "1");
    url.searchParams.set("offset", "0");
    url.searchParams.set("limit", "10");
    url.searchParams.set("total", "true");
    var res = await fetch(url.toString(), {
      headers: {
        "Referer": "https://music.163.com/",
        "User-Agent": USER_AGENT,
        "Cookie": buildCookieHeader()
      }
    });
    if (!res.ok) throw new Error("NetEase search HTTP " + res.status);
    var fallback = await res.json();
    songs = (fallback && fallback.result && fallback.result.songs) || [];
  }

  return {
    tracks: songs
      .filter(function(s) { return s && s.id && s.name; })
      .map(mapSong)
  };
}

async function fetchSongURL(songId, level) {
  var body = await eapiPost("/api/song/enhance/player/url/v1", {
    ids: "[" + String(songId) + "]",
    level: level,
    encodeType: "aac"
  });
  var list = (body && body.data) || [];
  return list.length ? list[0] : null;
}

export async function stream(params) {
  var songId = String(params.id || "").trim();
  if (!songId) throw new Error("Missing NetEase song id");

  var requested = (host.setting("quality") || "exhigh").trim() || "exhigh";
  var levels = [requested];
  if (requested !== "exhigh") levels.push("exhigh");
  if (requested !== "standard") levels.push("standard");

  var item = null;
  for (var i = 0; i < levels.length; i++) {
    try {
      var candidate = await fetchSongURL(songId, levels[i]);
      if (candidate && candidate.url) {
        item = candidate;
        break;
      }
    } catch (_) {}
  }

  if (!item || !item.url) {
    throw new Error("Track unavailable on NetEase Cloud Music (VIP or region restricted).");
  }

  var streamType = item.type ? String(item.type).toLowerCase() : "mp3";
  return {
    url: String(item.url),
    type: streamType,
    expiresIn: 900,
    isPreview: !!(item.freeTrialInfo && (item.freeTrialInfo.end > 0 || item.freeTrialInfo.start >= 0)),
    headers: {
      "Referer": "https://music.163.com/"
    }
  };
}

async function fetchSimiSongs(songId) {
  var url = "https://music.163.com/api/v1/discovery/simiSong?songid=" + encodeURIComponent(String(songId)) + "&limit=10";
  var res = await fetch(url, {
    headers: {
      "Referer": "https://music.163.com/",
      "User-Agent": USER_AGENT,
      "Cookie": buildCookieHeader()
    }
  });
  if (!res.ok) return [];
  var body = await res.json();
  return (body && body.songs) || [];
}

export async function recommend(params) {
  var seeds = Array.isArray(params && params.seeds) ? params.seeds : [];
  var limit = Math.max(10, Number(params && params.count) || 20);
  if (!seeds.length) return { tracks: [] };

  var seen = Object.create(null);
  var result = [];
  var hopQueue = [];

  for (var i = 0; i < Math.min(seeds.length, 3); i++) {
    var seed = seeds[i] || {};
    var query = [seed.artist || "", seed.title || ""].map(function(s) { return s.trim(); }).filter(Boolean).join(" ");
    if (!query) continue;
    try {
      var found = await search({ query: query });
      var first = found && found.tracks && found.tracks[0];
      if (!first) continue;
      seen[first.id] = true;
      var simi = await fetchSimiSongs(first.id);
      for (var j = 0; j < simi.length; j++) {
        var mapped = mapSong(simi[j]);
        if (!seen[mapped.id]) {
          seen[mapped.id] = true;
          result.push(mapped);
          hopQueue.push(mapped.id);
        }
      }
    } catch (_) {}
  }

  // Second hop if first-hop simiSong returned fewer than requested tracks.
  for (var h = 0; h < hopQueue.length && result.length < limit && h < 4; h++) {
    try {
      var more = await fetchSimiSongs(hopQueue[h]);
      for (var m = 0; m < more.length && result.length < limit; m++) {
        var mappedMore = mapSong(more[m]);
        if (!seen[mappedMore.id]) {
          seen[mappedMore.id] = true;
          result.push(mappedMore);
        }
      }
    } catch (_) {}
  }

  return { tracks: result.slice(0, limit) };
}
