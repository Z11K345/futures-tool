#!/usr/bin/env bash
# 单次刷新: 抓取 -> 校验 -> 发布到 gh-pages
# 由 .github/workflows/refresh.yml 循环调用(每轮间隔 5 分钟), 也可单独执行。
# 依赖环境变量: TOKEN(GITHUB_TOKEN), REPO(owner/name)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

echo "--- 抓取 $(TZ=Asia/Shanghai date '+%F %H:%M:%S') ---"
python3 fetch_quotes.py 2>&1 | grep -E "^\[LAP\]|^\[OK\]|^\[WARN\]|^\[FATAL\]" | tail -20

# 校验主数据是否有效, 并生成前端轮询用的 meta.json
OK=$(python3 - <<'PYEOF'
import json, datetime, sys
ok = False
try:
    d = json.load(open('data/quotes.json', encoding='utf-8'))
    cats = d.get('categories') or {}
    n = sum(len(v) for v in cats.values() if isinstance(v, list))
    ok = bool(d.get('updated_at')) and n > 10
    sys.stderr.write('  品种数=%d 数据时间=%s\n' % (n, d.get('updated_at')))
    if ok:
        json.dump({
            'updated_at': d.get('updated_at'),
            'trading_day': d.get('trading_day_cn'),
            'n': n,
            'published_at': datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ'),
        }, open('data/meta.json', 'w', encoding='utf-8'), ensure_ascii=False)
except Exception as e:
    sys.stderr.write('  校验失败: %s\n' % e)
print('true' if ok else 'false')
PYEOF
)

if [ "$OK" != "true" ]; then
    echo "!! 校验未通过, 本轮跳过发布(保留上一版数据)"
    exit 0
fi

# 信号变化检测(V4.6): 对比「今日」与「上一交易日」的均线排列。
#   盘中: 用实时价充当"今日收盘价"接入日K末尾(与技术指标同一套 merge_live_bar 逻辑),
#         与昨日排列对比 -> 盘中即可预警"今天正在转弱"
#   盘后: 日K已含当日, 退化为纯日K的"今日 vs 昨日"对比, 结果精确
# 结果写 data/changes.json(仅几KB), 供前端顶部警示条 + 机会列表标记使用。
python3 - <<'PYEOF'
import json
try:
    import tech_indicators as T          # 复用 merge_live_bar, 保证与盘中技术指标口径一致
    q = json.load(open('data/quotes.json', encoding='utf-8'))
    kl = json.load(open('data/kline_cache.json', encoding='utf-8'))
    tech = q.get('tech') or {}
    cats = q.get('categories') or {}
    secmap, live = {}, {}
    for k, v in cats.items():
        if k == 'overseas':
            continue                          # 外盘无日K对齐, 不参与
        for it in (v or []):
            if not isinstance(it, dict) or not it.get('code'):
                continue
            secmap[it['code']] = k
            try:
                last = float(it.get('last') or 0)
            except Exception:
                last = 0
            if last > 0 and not it.get('paused'):
                live[it['code']] = {
                    'date': it.get('date'), 'last': last, 'open': it.get('open'),
                    'high': it.get('high'), 'low': it.get('low'),
                    'volume': it.get('volume'), 'oi': it.get('oi'),
                }

    def arr(bars, end):
        """按 MA5/10/20/60 判定排列"""
        if end < 59:
            return ''
        def m(n):
            s = bars[max(0, end - n + 1):end + 1]
            return sum(b['c'] for b in s) / len(s) if s else 0
        m5, m10, m20, m60 = m(5), m(10), m(20), m(60)
        if m5 > m10 > m20 > m60:
            return '多头排列'
        if m5 < m10 < m20 < m60:
            return '空头排列'
        return '均线纠缠'

    out = []
    for code, klo in kl.items():
        bars = (klo or {}).get('bars') or []
        if len(bars) < 62:
            continue
        lv = live.get(code)
        # 合并"当日临时K线", 与技术指标完全同一逻辑
        bars, merged, _note = T.merge_live_bar(bars, lv)
        if len(bars) < 62:
            continue
        n = len(bars)
        today, prev = arr(bars, n - 1), arr(bars, n - 2)
        if not today or not prev or today == prev:
            continue
        up = lambda a: a == '多头排列'
        dn = lambda a: a == '空头排列'
        neu = lambda a: a == '均线纠缠'
        if (up(prev) and dn(today)) or (dn(prev) and up(today)):
            kind, lv_k = '反转', 3
        elif (up(prev) and neu(today)) or (dn(prev) and neu(today)):
            kind, lv_k = '走弱', 2
        elif neu(prev) and (up(today) or dn(today)):
            kind, lv_k = '新进', 1
        else:
            continue
        lb, pb = bars[n - 1], bars[n - 2]
        pct = (lb['c'] / pb['c'] - 1) * 100 if pb.get('c') else None
        t = tech.get(code) or {}
        out.append({
            'code': code,
            'cn': t.get('cn') or klo.get('cn') or code,
            'kind': kind, 'lv': lv_k,
            'prev': prev, 'today': today,
            'close': lb['c'],
            'pct': round(pct, 2) if pct is not None else None,
            'sector': secmap.get(code, ''),
            'date': lb.get('d', ''),
            'intraday': bool(merged and lv),   # True=盘中用实时价推算, 未收盘可能反复
        })
    out.sort(key=lambda x: (-x['lv'], x['code']))
    n_intra = sum(1 for x in out if x['intraday'])
    json.dump({'generated': q.get('updated_at'), 'trading_day': q.get('trading_day_cn'),
               'intraday': n_intra > 0, 'n': len(out), 'items': out},
              open('data/changes.json', 'w', encoding='utf-8'), ensure_ascii=False)
    print('  变化检测: %d 个品种 (反转%d 走弱%d 新进%d; 其中盘中推算%d)' % (
        len(out),
        sum(1 for x in out if x['kind'] == '反转'),
        sum(1 for x in out if x['kind'] == '走弱'),
        sum(1 for x in out if x['kind'] == '新进'),
        n_intra))
except Exception as e:
    print('  变化检测失败(不影响主流程): %s' % e)
PYEOF

echo "--- 发布 $(TZ=Asia/Shanghai date '+%F %H:%M:%S') ---"
# 页面文件以 main 分支最新为准: 循环任务启动时 checkout 的是当次版本,
# 之后改了页面若不重新拉取, 每轮发布都会把改动覆盖回旧版
git fetch -q origin main 2>/dev/null \
  && git checkout -q origin/main -- index.html sw.js manifest.json 2>/dev/null \
  || echo "   (未取到 main 最新页面文件, 沿用本次 checkout 版本)"

# 抓取脚本同样回拉到 main 最新版。长循环任务(5.5 小时一班)启动时 checkout 的是当时
# 的代码, 之后修了抓取逻辑若不重新拉取, 这一整班都会用旧代码跑 ——
# 表现为"改了 term_structure.py / basis.py, 线上数据格式却不变, 要等下一班交接才生效"。
# 放在每轮开头执行, 使代码改动在下一轮(≤5 分钟)即生效。
git checkout -q origin/main -- *.py 2>/dev/null \
  || echo "   (未取到 main 最新抓取脚本, 沿用本次 checkout 版本)"
find . -maxdepth 1 -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null

rm -rf /tmp/pub && mkdir -p /tmp/pub
# 跳过 Jekyll 构建, 直接发布静态文件(更快, 也不会被 Jekyll 处理 HTML)
touch /tmp/pub/.nojekyll
cp index.html sw.js manifest.json /tmp/pub/ 2>/dev/null || true
cp -r lib /tmp/pub/ 2>/dev/null || true
cp icon-192.png icon-512.png icon.svg /tmp/pub/ 2>/dev/null || true
cp -r data /tmp/pub/
# 抓取缓存不发布: 前端不加载, 且省去每轮 11MB 传输(它走 Actions cache 传递)
rm -f /tmp/pub/data/kline_cache.json /tmp/pub/data/basis_days.json
cd /tmp/pub || exit 1
git init -q
git checkout -q -b gh-pages
git add -A
git -c user.name='github-actions[bot]' \
    -c user.email='github-actions[bot]@users.noreply.github.com' \
    commit -q -m "data $(date -u +'%Y-%m-%dT%H:%M:%SZ')"
git push -q -f "https://x-access-token:${TOKEN}@github.com/${REPO}.git" gh-pages
echo "   已发布"
