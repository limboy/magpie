var USER_AGENT = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

function parseDurationSeconds(text) {
  if (!text) return 0;
  var m = String(text).trim().match(/^(?:(\d+):)?(\d+):(\d{2})$/);
  if (!m) return 0;
  var hours = m[1] ? Number(m[1]) : 0;
  var mins = Number(m[2]);
  var secs = Number(m[3]);
  return hours * 3600 + mins * 60 + secs;
}

function upgradeThumbnail(url) {
  if (!url) return null;
  var normalized = url.indexOf("//") === 0 ? "https:" + url : url;
  return normalized.replace(/=w\d+-h\d+[^&]*/, "=w544-h544-l90-rj");
}

function extractBestThumbnail(renderer) {
  var list = renderer
    && renderer.thumbnail
    && renderer.thumbnail.musicThumbnailRenderer
    && renderer.thumbnail.musicThumbnailRenderer.thumbnail
    && renderer.thumbnail.musicThumbnailRenderer.thumbnail.thumbnails;
  if (!Array.isArray(list) || !list.length) return null;
  var best = list[list.length - 1];
  return best && best.url ? upgradeThumbnail(best.url) : null;
}

function extractVideoId(renderer) {
  if (renderer.playlistItemData && renderer.playlistItemData.videoId) {
    return String(renderer.playlistItemData.videoId);
  }
  var overlay = renderer.overlay
    && renderer.overlay.musicItemThumbnailOverlayRenderer
    && renderer.overlay.musicItemThumbnailOverlayRenderer.content
    && renderer.overlay.musicItemThumbnailOverlayRenderer.content.musicPlayButtonRenderer;
  var watch = overlay
    && overlay.playNavigationEndpoint
    && overlay.playNavigationEndpoint.watchEndpoint;
  if (watch && watch.videoId) return String(watch.videoId);

  var flex = renderer.flexColumns || [];
  for (var i = 0; i < flex.length; i++) {
    var runs = flex[i]
      && flex[i].musicResponsiveListItemFlexColumnRenderer
      && flex[i].musicResponsiveListItemFlexColumnRenderer.text
      && flex[i].musicResponsiveListItemFlexColumnRenderer.text.runs;
    if (!Array.isArray(runs)) continue;
    for (var j = 0; j < runs.length; j++) {
      var ep = runs[j].navigationEndpoint && runs[j].navigationEndpoint.watchEndpoint;
      if (ep && ep.videoId) return String(ep.videoId);
    }
  }
  return "";
}

function parseResponsiveItem(renderer) {
  var videoId = extractVideoId(renderer);
  if (!videoId) return null;

  var cols = renderer.flexColumns || [];
  var titleRuns = cols[0]
    && cols[0].musicResponsiveListItemFlexColumnRenderer
    && cols[0].musicResponsiveListItemFlexColumnRenderer.text
    && cols[0].musicResponsiveListItemFlexColumnRenderer.text.runs;
  var title = Array.isArray(titleRuns)
    ? titleRuns.map(function(r) { return r.text || ""; }).join("").trim()
    : "";
  if (!title) return null;

  var metaRuns = cols[1]
    && cols[1].musicResponsiveListItemFlexColumnRenderer
    && cols[1].musicResponsiveListItemFlexColumnRenderer.text
    && cols[1].musicResponsiveListItemFlexColumnRenderer.text.runs;

  var segments = [];
  var current = [];
  if (Array.isArray(metaRuns)) {
    for (var i = 0; i < metaRuns.length; i++) {
      var text = metaRuns[i].text || "";
      if (text.trim() === "•" || text.trim() === "·") {
        if (current.length) {
          segments.push(current);
          current = [];
        }
      } else {
        current.push(metaRuns[i]);
      }
    }
    if (current.length) segments.push(current);
  }

  var artist = "";
  var album = "";
  var duration = 0;

  for (var s = 0; s < segments.length; s++) {
    var segRuns = segments[s];
    var joined = segRuns.map(function(r) { return r.text || ""; }).join("").trim();
    if (!joined) continue;
    if (/^(song|video|single|ep)$/i.test(joined)) continue;
    if (/^\d+(?:\.\d+)?[KMB]?\s+plays?$/i.test(joined)) continue;

    var dur = parseDurationSeconds(joined);
    if (dur > 0) {
      duration = dur;
      continue;
    }

    var pageType = "";
    for (var r = 0; r < segRuns.length; r++) {
      var browse = segRuns[r].navigationEndpoint && segRuns[r].navigationEndpoint.browseEndpoint;
      var cfg = browse
        && browse.browseEndpointContextSupportedConfigs
        && browse.browseEndpointContextSupportedConfigs.browseEndpointContextMusicConfig;
      if (cfg && cfg.pageType) {
        pageType = cfg.pageType;
        break;
      }
    }

    if (pageType === "MUSIC_PAGE_TYPE_ALBUM") {
      album = joined;
    } else if (pageType === "MUSIC_PAGE_TYPE_ARTIST" || !artist) {
      artist = artist ? artist + ", " + joined : joined;
    } else if (!album) {
      album = joined;
    }
  }

  return {
    id: videoId,
    title: title,
    artist: artist,
    album: album,
    duration: duration,
    artworkUrl: extractBestThumbnail(renderer),
    pageUrl: "https://music.youtube.com/watch?v=" + encodeURIComponent(videoId)
  };
}

function collectRenderers(node, out) {
  if (!node || typeof node !== "object") return;
  if (Array.isArray(node)) {
    for (var i = 0; i < node.length; i++) collectRenderers(node[i], out);
    return;
  }
  if (node.musicResponsiveListItemRenderer) {
    var parsed = parseResponsiveItem(node.musicResponsiveListItemRenderer);
    if (parsed) out.push(parsed);
  }
  var keys = Object.keys(node);
  for (var k = 0; k < keys.length; k++) {
    var key = keys[k];
    if (key === "musicResponsiveListItemRenderer") continue;
    collectRenderers(node[key], out);
  }
}

function hasCJK(text) {
  return /[\u3400-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]/.test(String(text || ""));
}

async function innerTubePost(endpoint, body, preferCJK) {
  var res = await fetch("https://music.youtube.com/youtubei/v1/" + endpoint + "?prettyPrint=false", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Origin": "https://music.youtube.com",
      "Referer": "https://music.youtube.com/",
      "User-Agent": USER_AGENT
    },
    body: JSON.stringify(Object.assign({
      context: {
        client: {
          clientName: "WEB_REMIX",
          clientVersion: "1.20250101.01.00",
          hl: preferCJK ? "zh-CN" : "en",
          gl: preferCJK ? "TW" : "US"
        }
      }
    }, body))
  });
  if (!res.ok) throw new Error("YouTube Music HTTP " + res.status);
  return await res.json();
}

async function searchInnerTube(query) {
  var body = await innerTubePost("search", {
    query: query,
    params: "EgWKAQIIAWoKEAkQBRAKEAMQBA=="
  }, hasCJK(query));
  var tracks = [];
  collectRenderers(body, tracks);
  var seen = Object.create(null);
  return tracks.filter(function(t) {
    if (seen[t.id]) return false;
    seen[t.id] = true;
    return true;
  }).slice(0, 10);
}

function parsePanelVideoRenderer(renderer) {
  var videoId = renderer && renderer.videoId ? String(renderer.videoId) : "";
  if (!videoId) return null;

  var titleRuns = renderer.title && renderer.title.runs;
  var title = Array.isArray(titleRuns)
    ? titleRuns.map(function(r) { return r.text || ""; }).join("").trim()
    : "";
  if (!title) return null;

  var bylineRuns = (renderer.longBylineText && renderer.longBylineText.runs)
    || (renderer.shortBylineText && renderer.shortBylineText.runs)
    || [];
  var bylineText = bylineRuns.map(function(r) { return r.text || ""; }).join("");
  // Skip casual user-uploaded videos with view/like counters in the byline.
  if (/(?:views?|次观看|likes?|人赞)/i.test(bylineText)) return null;

  var segments = [];
  var current = [];
  for (var i = 0; i < bylineRuns.length; i++) {
    var txt = bylineRuns[i].text || "";
    if (txt.trim() === "•" || txt.trim() === "·") {
      if (current.length) { segments.push(current); current = []; }
    } else {
      current.push(bylineRuns[i]);
    }
  }
  if (current.length) segments.push(current);

  var artist = "";
  var album = "";
  for (var s = 0; s < segments.length; s++) {
    var seg = segments[s];
    var joined = seg.map(function(r) { return r.text || ""; }).join("").trim();
    if (!joined) continue;
    if (/^\d{4}年?$/.test(joined)) continue;
    var pageType = "";
    for (var r = 0; r < seg.length; r++) {
      var browse = seg[r].navigationEndpoint && seg[r].navigationEndpoint.browseEndpoint;
      var cfg = browse
        && browse.browseEndpointContextSupportedConfigs
        && browse.browseEndpointContextSupportedConfigs.browseEndpointContextMusicConfig;
      if (cfg && cfg.pageType) { pageType = cfg.pageType; break; }
    }
    if (pageType === "MUSIC_PAGE_TYPE_ALBUM") {
      album = joined;
    } else if (pageType === "MUSIC_PAGE_TYPE_ARTIST" || !artist) {
      artist = artist ? artist + ", " + joined : joined;
    } else if (!album) {
      album = joined;
    }
  }

  var lenRuns = renderer.lengthText && renderer.lengthText.runs;
  var lenText = Array.isArray(lenRuns)
    ? lenRuns.map(function(r) { return r.text || ""; }).join("").trim()
    : (renderer.lengthText && renderer.lengthText.simpleText ? renderer.lengthText.simpleText : "");
  var duration = parseDurationSeconds(lenText);

  var thumbs = renderer.thumbnail && renderer.thumbnail.thumbnails;
  var thumb = Array.isArray(thumbs) && thumbs.length ? upgradeThumbnail(thumbs[thumbs.length - 1].url) : null;

  return {
    id: videoId,
    title: title,
    artist: artist,
    album: album,
    duration: duration,
    artworkUrl: thumb,
    pageUrl: "https://music.youtube.com/watch?v=" + encodeURIComponent(videoId)
  };
}

function collectPanelVideos(node, out) {
  if (!node || typeof node !== "object") return;
  if (Array.isArray(node)) {
    for (var i = 0; i < node.length; i++) collectPanelVideos(node[i], out);
    return;
  }
  if (node.playlistPanelVideoRenderer) {
    var parsed = parsePanelVideoRenderer(node.playlistPanelVideoRenderer);
    if (parsed) out.push(parsed);
  }
  var keys = Object.keys(node);
  for (var k = 0; k < keys.length; k++) {
    if (keys[k] === "playlistPanelVideoRenderer") continue;
    collectPanelVideos(node[keys[k]], out);
  }
}

export async function recommend(params) {
  var seeds = Array.isArray(params && params.seeds) ? params.seeds : [];
  var limit = Math.max(10, Number(params && params.count) || 20);
  if (!seeds.length) return { tracks: [] };

  var lists = [];
  var seedIds = Object.create(null);

  for (var i = 0; i < Math.min(seeds.length, 3); i++) {
    var seed = seeds[i] || {};
    var query = [seed.artist || "", seed.title || ""].map(function(s) { return s.trim(); }).filter(Boolean).join(" ");
    if (!query) continue;
    try {
      var matches = await searchInnerTube(query);
      if (!matches.length && seed.title) {
        matches = await searchInnerTube(String(seed.title).trim());
      }
      if (!matches.length) continue;
      var seedId = matches[0].id;
      seedIds[seedId] = true;
      var nextBody = await innerTubePost("next", {
        videoId: seedId,
        playlistId: "RDAMVM" + seedId,
        isAudioOnly: true
      }, hasCJK(query));
      var radioTracks = [];
      collectPanelVideos(nextBody, radioTracks);
      if (radioTracks.length) lists.push(radioTracks);
    } catch (_) {}
  }

  var merged = [];
  var seen = Object.create(null);
  var round = 0;
  var keepGoing = true;
  while (keepGoing && merged.length < limit) {
    keepGoing = false;
    for (var l = 0; l < lists.length; l++) {
      if (round < lists[l].length) {
        keepGoing = true;
        var item = lists[l][round];
        if (!seedIds[item.id] && !seen[item.id]) {
          seen[item.id] = true;
          merged.push(item);
          if (merged.length >= limit) break;
        }
      }
    }
    round++;
  }
  return { tracks: merged };
}

async function searchWithYtDlp(query) {
  var result = await host.spawn("yt-dlp", [
    "--no-warnings",
    "--flat-playlist",
    "--dump-single-json",
    "ytsearch6:" + query
  ]);
  if (result.status !== 0) {
    throw new Error((result.stderr || "yt-dlp search failed").trim());
  }
  var parsed = JSON.parse(result.stdout || "{}");
  var entries = Array.isArray(parsed.entries) ? parsed.entries : [];
  return entries.filter(function(e) { return e && e.id && e.title; }).map(function(e) {
    var thumbs = Array.isArray(e.thumbnails) ? e.thumbnails : [];
    var thumb = thumbs.length ? thumbs[thumbs.length - 1].url : null;
    return {
      id: String(e.id),
      title: String(e.title),
      artist: String(e.uploader || e.channel || "").replace(/\s*-\s*Topic$/i, ""),
      album: "",
      duration: Number(e.duration) || 0,
      artworkUrl: thumb,
      pageUrl: "https://music.youtube.com/watch?v=" + encodeURIComponent(String(e.id))
    };
  });
}

export async function search(params) {
  var query = (params.query || "").trim();
  if (!query) return { tracks: [] };
  try {
    var tracks = await searchInnerTube(query);
    if (tracks.length > 0) return { tracks: tracks };
  } catch (_) {}
  var fallback = await searchWithYtDlp(query);
  return { tracks: fallback };
}

export async function stream(params) {
  var videoId = String(params.id || "").trim();
  if (!videoId) throw new Error("Missing YouTube video id");

  var args = [
    "--no-playlist",
    "--no-warnings",
    "-f",
    "234/233/bestaudio[protocol^=m3u8]/bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]/140/139",
    "--print",
    "%(protocol)s\t%(ext)s\t%(url)s"
  ];

  var browser = (host.setting("cookiesFromBrowser") || "").trim().toLowerCase();
  if (browser && browser !== "arc") {
    args.push("--cookies-from-browser", browser);
  }
  args.push("https://music.youtube.com/watch?v=" + encodeURIComponent(videoId));

  var result = await host.spawn("yt-dlp", args);
  if (result.status !== 0) {
    var err = (result.stderr || "").trim();
    if (/sign in to confirm/i.test(err)) {
      throw new Error("YouTube requested sign-in. Choose Browser Cookies in Radio Settings.");
    }
    throw new Error(err || "Unable to load YouTube Music audio stream.");
  }

  var lines = (result.stdout || "").split(/\r?\n/).map(function(l) { return l.trim(); }).filter(Boolean);
  for (var i = lines.length - 1; i >= 0; i--) {
    var parts = lines[i].split("\t");
    if (parts.length >= 3) {
      var proto = parts[0].trim().toLowerCase();
      var ext = parts[1].trim().toLowerCase();
      var url = parts.slice(2).join("\t").trim();
      if (/^https?:\/\//i.test(url)) {
        var isHLS = proto.indexOf("m3u8") >= 0 || url.indexOf("hls_playlist") >= 0 || /\.m3u8(\?|$)/i.test(url);
        return {
          url: url,
          type: isHLS ? "m3u8" : (ext === "mp4" || ext === "m4a" ? "m4a" : (ext || "m4a")),
          expiresIn: 3600
        };
      }
    }
  }
  throw new Error("No playable audio stream returned by YouTube Music.");
}
