var SITES = ['https://huangguoai.com', 'https://huangguoai.io'];
var siteIndex = 0;
var SITE = SITES[siteIndex];
var UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

function switchSite() {
  siteIndex = (siteIndex + 1) % SITES.length;
  SITE = SITES[siteIndex];
  PIN_IP = '';
  PIN_AT = 0;
  return SITE;
}

function headers(extra) {
  var base = { 'User-Agent': UA, 'Referer': SITE + '/', 'Accept': 'application/json' };
  if (extra) for (var k in extra) base[k] = extra[k];
  return base;
}

var PIN_IP = '';
var PIN_AT = 0;

function pinnedIP() {
  if (PIN_IP && Date.now() - PIN_AT < 300000) return PIN_IP;
  try {
    var res = host.fetch({
      url: 'https://dns.alidns.com/resolve?name=' + SITE.replace('https://', '') + '&type=A',
      method: 'GET',
      headers: { 'Accept': 'application/dns-json' },
      timeoutMs: 8000
    });
    if (res && res.status === 200) {
      var body = JSON.parse(res.body || '{}');
      var list = body.Answer || [];
      for (var i = 0; i < list.length; i++) {
        var row = list[i];
        if (row && Number(row.type) === 1 && row.data) {
          PIN_IP = String(row.data);
          PIN_AT = Date.now();
          return PIN_IP;
        }
      }
    }
  } catch (error) {}
  return '';
}

function fetchOnce(path, options) {
  var req = { url: SITE + path, method: 'GET', headers: headers(), timeoutMs: 25000 };
  if (options) for (var k in options) req[k] = options[k];
  var direct = pinnedIP();
  if (direct) req.resolveIP = direct;
  try {
    return host.fetch(req);
  } catch (error) {
    if (!direct) throw error;
    PIN_IP = '';
    PIN_AT = 0;
    delete req.resolveIP;
    return host.fetch(req);
  }
}

function siteShouldRotate(res) {
  if (!res) return true;
  var code = Number(res.status) || 0;
  return code === 0 || code === 403 || code === 429 || code >= 500;
}

function apiFetch(path, options) {
  var lastError = null;
  for (var attempt = 0; attempt < SITES.length; attempt++) {
    try {
      var res = fetchOnce(path, options);
      if (!siteShouldRotate(res) || attempt === SITES.length - 1) return res;
    } catch (error) {
      lastError = error;
    }
    switchSite();
  }
  if (lastError) throw lastError;
  throw new Error('黄果接口暂不可用');
}

function getJSON(path) {
  var res = apiFetch(path);
  if (!res || res.status !== 200) throw new Error('黄果接口返回 ' + (res && res.status));
  var body = JSON.parse(res.body || '{}');
  return body.data || {};
}

function postJSON(path, payload) {
  var res = apiFetch(path, {
    method: 'POST',
    headers: headers({ 'Content-Type': 'application/json' }),
    body: JSON.stringify(payload || {})
  });
  if (!res || res.status !== 200) throw new Error('黄果接口返回 ' + (res && res.status));
  var body = JSON.parse(res.body || '{}');
  return body.data || {};
}

function absolute(url) {
  var s = String(url || '');
  if (!s) return '';
  if (/^https?:/i.test(s)) return s;
  return SITE + (s.charAt(0) === '/' ? s : '/' + s);
}

function dramaOf(v) {
  var vid = String(v.id || '');
  return {
    id: 'huangguo-official:' + vid,
    source: 'huangguo-official',
    sourceId: vid,
    title: String(v.title || ''),
    desc: String(v.description || ''),
    cover: absolute(v.cover),
    totalEpisode: Number(v.episode_count || v.total_episodes || 0)
  };
}

function pageResult(data, page) {
  var pg = data.pagination || {};
  return {
    items: (data.items || []).map(dramaOf),
    hasMore: Number(pg.page || page) < Number(pg.pages || 1)
  };
}

exports.categories = function () {
  return [
    { id: '', name: '全部' },
    { id: 'hot', name: '热门' },
    { id: 'new', name: '最新' },
    { id: '24', name: '短剧' }
  ];
};

exports.catalogPage = function (page, category) {
  var p = Math.max(1, Number(page) || 1);
  var cate = String((category && category.id) || '');
  var path = '/api/videos?page=' + p + '&size=24';
  if (cate === 'hot') path += '&sort=hot';
  else if (cate === 'new') path += '&sort=latest';
  else if (cate) path += '&cate_id=' + encodeURIComponent(cate);
  return pageResult(getJSON(path), p);
};

exports.search = function (page, query) {
  var p = Math.max(1, Number(page) || 1);
  var q = String(query || '').trim();
  if (!q) return { items: [], hasMore: false };
  var data = getJSON('/api/search?q=' + encodeURIComponent(q) + '&page=' + p);
  return pageResult(data, p);
};

exports.detail = function (sourceId) {
  var id = String(sourceId || '');
  if (id.indexOf(':') >= 0) id = id.split(':').pop();
  if (!id) throw new Error('缺少剧集编号');
  var data = getJSON('/api/videos/' + encodeURIComponent(id));
  var drama = dramaOf(data);
  drama.id = 'huangguo-official:' + id;
  var chapters = [];
  var episodes = data.episodes || [];
  for (var i = 0; i < episodes.length; i++) {
    var ep = episodes[i];
    var n = Number(ep.ep_num || 0) || i + 1;
    chapters.push({
      id: 'huangguo-official:' + id + ':' + n,
      title: String(ep.title || ('第' + n + '集')),
      currentEpisode: n,
      videoUrl: '',
      pageUrl: SITE + '/video/' + id + '/'
    });
  }
  return { drama: drama, chapters: chapters };
};

exports.resolveMedia = function (task) {
  var chapter = (task && task.chapter) || {};
  var drama = (task && task.drama) || {};
  var dramaId = String(drama.id || task.dramaId || '');
  if (dramaId.indexOf(':') >= 0) dramaId = dramaId.split(':').pop();
  var ep = String(chapter.currentEpisode || '');
  if (!ep) {
    var cid = String(chapter.id || '');
    if (cid.indexOf(':') >= 0) ep = cid.split(':').pop();
  }
  if (!dramaId || !ep) throw new Error('缺少播放参数');
  var data = postJSON('/api/videos/' + encodeURIComponent(dramaId) + '/episodes/' + encodeURIComponent(ep) + '/playback', {});
  var streams = data.streams || {};
  var url = String(streams.main || streams.preview || '');
  if (!url) throw new Error('黄果未返回播放地址');
  return { url: url, referer: SITE + '/' };
};
