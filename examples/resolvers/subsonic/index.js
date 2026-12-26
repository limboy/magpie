function baseConfig() {
  var server = (host.setting("server") || "").trim().replace(/\/+$/, "");
  var username = (host.setting("username") || "").trim();
  var password = host.setting("password") || "";
  if (!server || !username || !password) {
    throw new Error("Configure Server URL, Username, and Password in Settings.");
  }
  return { server: server, username: username, password: password };
}

function buildURL(endpoint, extraParams) {
  var cfg = baseConfig();
  var salt = Math.random().toString(36).slice(2, 12);
  var token = host.crypto.md5(cfg.password + salt);
  var url = new URL(cfg.server + "/rest/" + endpoint);
  url.searchParams.set("u", cfg.username);
  url.searchParams.set("t", token);
  url.searchParams.set("s", salt);
  url.searchParams.set("v", "1.16.1");
  url.searchParams.set("c", "Magpie");
  url.searchParams.set("f", "json");
  if (extraParams) {
    var keys = Object.keys(extraParams);
    for (var i = 0; i < keys.length; i++) {
      var val = extraParams[keys[i]];
      if (val !== undefined && val !== null && val !== "") {
        url.searchParams.set(keys[i], String(val));
      }
    }
  }
  return url.toString();
}

export async function search(params) {
  var query = (params.query || "").trim();
  if (!query) return { tracks: [] };

  var res = await fetch(buildURL("search3", {
    query: query,
    songCount: 10,
    albumCount: 0,
    artistCount: 0
  }));
  if (!res.ok) throw new Error("Subsonic HTTP " + res.status);

  var body = await res.json();
  var sub = body["subsonic-response"] || {};
  if (sub.status !== "ok") {
    var msg = sub.error && sub.error.message ? sub.error.message : "Subsonic API error";
    throw new Error(msg);
  }

  var songs = (sub.searchResult3 && sub.searchResult3.song) || [];
  return {
    tracks: songs.map(function(song) {
      return {
        id: String(song.id),
        title: song.title || "",
        artist: song.artist || "",
        album: song.album || "",
        duration: Number(song.duration) || 0,
        artworkUrl: song.coverArt ? buildURL("getCoverArt", { id: song.coverArt, size: 600 }) : null
      };
    })
  };
}

export function stream(params) {
  var format = host.setting("format") || "raw";
  var extra = { id: params.id };
  if (format && format !== "raw") {
    extra.format = format;
  }
  return {
    url: buildURL("stream", extra),
    type: format === "raw" ? undefined : format
  };
}
