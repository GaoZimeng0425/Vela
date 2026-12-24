// 弹簧:与 Compose 的 spring(dampingRatio, stiffness) 同一个公式(质量 1),算成 CSS linear() 曲线
const G = { motion: true, speed: 1 }
const SPRING = {
  fast:    { z: .9, k: 1400, name: '快速位移', use: '小零件:按钮、徽标' },
  spatial: { z: .9, k: 700,  name: '默认位移', use: '卡片、胶囊、气泡' },
  slow:    { z: .9, k: 300,  name: '慢速位移', use: '整屏:面板、换页' },
  bounce:  { z: .8, k: 380,  name: '重点时刻(略回弹)', use: '只给两处:认出二维码、放行' },
  fade:    { z: 1,  k: 1600, name: '默认显隐', use: '透明度、颜色' },
}
for (const s of Object.values(SPRING)) {
  const pts = [0], w = Math.sqrt(s.k), dt = 1 / 960
  let x = 0, v = 0, n = 0
  while (n++ < 2000) {
    v += (-s.k * (x - 1) - 2 * s.z * w * v) * dt; x += v * dt
    if (n % 8 === 0) pts.push(+x.toFixed(4))
    if (Math.abs(x - 1) < .002 && Math.abs(v) < .05) break
  }
  pts.push(1); s.ms = Math.round(n * dt * 1000); s.ease = `linear(${pts.join(',')})`
}
const buzz = p => { try { navigator.vibrate && navigator.vibrate(p) } catch {} }

const TPL = `<div class="ph">
  <div class="sb"><span class="clock">10:42</span><span>▲ ▮</span></div>
  <div class="lay home">
    <div class="list"></div>
    <div class="hdr"><i class="sail"></i><div style="flex:1;cursor:pointer" data-go="cut:0"><b>书房的 Mac</b><small><i class="dot"></i><span class="st">在线</span></small></div><button class="ic" data-go="menu:0" aria-label="菜单">⋯</button></div>
    <div class="lay va">
      <h4>等你</h4><button class="row you" data-go="nod:0"><i class="dot you"></i><div>清一圈缓存<small>要删掉 3 个旧目录</small></div>›</button>
      <h4>在做</h4><button class="row" data-go="look:2"><i class="spin"></i><div>写周报<small>终端 导出这周的数据</small></div>7 步</button>
      <button class="row"><i class="spin"></i><div>整理下载目录<small>看图片 认截图里的日期</small></div>3 步</button>
      <h4>刚做完</h4><button class="row"><span>✓</span><div>订周四的会议室<small>订到了 14:00,3 楼小间</small></div></button>
      <button class="peek"><div class="grab"></div>对话<div class="sk" style="width:80%"></div><div class="sk" style="width:55%"></div></button>
    </div>
    <div class="dock">
      <button class="cap" data-go="look:1"><i class="spin"></i><div class="win"><span>写周报 · 终端 导出这周的数据</span></div><em>2</em></button>
      <div class="deck"></div>
      <div class="comp"><button class="gear" data-go="mode:0" aria-label="权限档"><span>标准</span><svg width="10" height="10" viewBox="0 0 10 10" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M2 3.5 5 6.5 8 3.5"/></svg></button><span class="ph-t">说点什么…</span><button class="mic" data-mic aria-label="按住说"><svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="9" y="3" width="6" height="11" rx="3" fill="currentColor"/><path d="M5 11a7 7 0 0 0 14 0M12 18v3"/></svg></button>
        <button class="go" aria-label="发送">↑</button><div class="vo"><div class="txt"></div><div class="wave">${'<i></i>'.repeat(24)}</div><div class="hint"><span>松开发出</span><span>上滑取消</span></div></div></div>
    </div>
    <div class="kb"></div>
    <div class="cut"><span>已断开<small>不收审批,也不收结果</small></span><button class="b k" data-go="cut:2">连上</button></div>
    <div class="vc"><div class="tabs"><button class="on" data-tab="0">对话</button><button data-tab="1">任务 · 1 件等你</button></div></div>
  </div>
  <div class="scrim"></div>
  <div class="panel now"><div class="grab"></div><h2>现在</h2>
    <h4>等你 1</h4><button class="row you" data-go="nod:0"><i class="dot you"></i><div>清一圈缓存<small>要删掉 3 个旧目录</small></div>›</button>
    <h4>在做 2</h4><button class="row r-week" data-go="look:2"><i class="spin"></i><div>写周报<small>终端 导出这周的数据</small></div>7 步</button>
    <button class="row"><i class="spin"></i><div>整理下载目录<small>看图片 认截图里的日期</small></div>3 步</button>
    <h4>刚做完</h4><button class="row"><span>✓</span><div>订周四的会议室<small>订到了 14:00,3 楼小间</small></div></button></div>
  <div class="pop modes"><h4>权限档</h4>
    <button><div>只读规划<small>只给办法,不动手</small></div></button><button class="on"><div>标准<small>要确认的动作先等你点头</small></div><i>✓</i></button><button data-go="mode:1"><div>自动放行<small>不逐个问,做完汇报</small></div></button>
    <h4>思考强度</h4><div class="lv"><span class="on">低</span><span>高</span><span>最大</span></div></div>
  <div class="pop menu"><button data-go="menu:1"><div>会话<small>切回以前的一段</small></div>›</button><button data-go="cut:0"><div>连接设备<small>书房的 Mac · 在线</small></div>›</button><hr><button data-ring><div>铃声<small>提醒、任务有结果时响一声</small></div><span class="sw on"><i></i></span></button><button data-fresh><div>重新开始对话</div></button></div>
  <div class="lay page"><div class="hdr"><button class="ic" data-back aria-label="返回">←</button><b style="flex:1"></b></div><div class="bd"></div></div>
  <div class="lay detail"><div class="hdr"><button class="ic" data-go="look:1" aria-label="返回">←</button><b style="flex:1">任务</b></div>
    <h1>写周报</h1><div class="did">在做 · 第 7 步 · 5 分钟</div>
    <div class="nowbox"><div class="did">现在</div><b>终端</b><div>导出这周完成的事项</div><div class="segs"><i></i><i></i><i class="f"></i><i></i><i></i><i></i><i class="c"></i></div></div>
    <div class="gstep"><span>跑了 4 条命令<br><small>1 条没成,换了办法</small></span>›</div><div class="gstep"><span>翻了 2 次记录</span>›</div><div class="gstep"><span>派下来的原话</span>›</div>
    <div class="act"><button class="b stop" data-go="look:3">停下</button><button class="b k">给它捎句话…</button></div></div>
  <div class="lay pair"><button class="ic back0" data-go="pair:0" aria-label="返回">←</button><h1>对准 Mac 上的二维码</h1><p>在 Mac 上打开 Vela 设置里的「手机」</p><div class="view" data-go="pair:2"><i></i><i></i><i></i><i></i><div class="qr"></div></div>
    <div class="pcard"><h3>有事要你点头时,叫你一声?</h3><p>只在 Vela 等你拿主意、或事情做完时响。</p><div class="btns"><button class="b" data-go="pair:4">以后再说</button><button class="b k" data-go="pair:4">好</button></div></div></div>
  <div class="lay hello"><i class="sail"></i><h1>连上你的 Mac</h1><p>配对一次就行,换网络不用重来</p>
    <ol><li><b>在 Mac 上打开 Vela 设置里的「手机」</b></li><li><b>打开「允许手机连接」</b>,会出现一个二维码</li><li><b>点下面的按钮</b>,用这台手机扫它</li></ol>
    <button class="b k" data-go="pair:1">扫码配对</button><small>点了才会打开相机,只用来认二维码</small></div>
  <div class="lay lock"><div class="clk">10:42</div><div class="did">12 月 24 日 星期四</div><div class="ns"></div><div class="fp"><i></i>解一次锁就放行</div></div>
  <div class="toast"></div>
</div>`

const MSG = {
  me: t => `<div class="me">${t}</div>`,
  it: t => `<div class="it">${t}</div>`,
  did: t => `<div class="did">${t}</div>`,
  task: (t, s) => `<button class="tcard" data-go="look:2" style="text-align:left">${t}<small>${s}</small></button>`,
}
const APPROVALS = [
  { t: '清一圈缓存', q: '要删掉 3 个旧目录', c: 'rm -rf ~/Library/Caches/Vela/scratch', w: '只影响 Vela 自己的缓存,删了会重新生成。' },
  { t: '写周报', q: '要往「周报」文件夹写一个文件', c: '~/Documents/周报/2026-52.md', w: '新建,不覆盖旧的。' },
]
/** 都答完以后在做的几件;被拒绝的那件不在里面 */
const DOING = ['清一圈缓存 · 终端 在删旧目录', '写周报 · 终端 导出这周的数据', '整理下载目录 · 看图片 认截图里的日期']
const card = (a, i, n) => `<div class="ap"><div style="display:flex;justify-content:space-between;align-items:center"><span><span class="badge">等你点头</span> <span class="did">${a.t}</span></span><span>${n > 1 ? `<span class="cnt">${i} / ${n}</span>` : ''} <button data-ask="D4" aria-label="始终允许" style="padding:6px 4px 6px 10px">⋯</button></span></div>
  <h3>${a.q}</h3><div class="code">${a.c}</div><div class="why">${a.w}</div><div class="btns"><button class="b" data-no>拒绝</button><button class="b k" data-yes>放行</button></div><div class="left"><i></i></div></div>`

class Phone {
  constructor(host, scale) {
    host.className = 'frame'; if (scale) host.style.setProperty('--s', scale)
    this.host = host; this.gen = 0; this.live = false; this.reset()
  }
  reset() { this.gen++; this.ai = 0; this.no = []; this.host.innerHTML = TPL; this.el = this.host.firstElementChild; this.say([MSG.it('<div class="sk" style="width:270px"></div><div class="sk" style="width:190px"></div>'), MSG.me('周四下午帮我订个会议室'), MSG.task('订周四的会议室', '订到了 14:00,3 楼小间'), MSG.it('订好了,邀请也发给大家了。'), MSG.me('把这周的周报写了,数据用看板上的'), MSG.did('翻了记录,派了 1 件活'), MSG.it('开始写了。数据从看板导,写完给你过目。')]) }
  $(s) { return this.el.querySelector(s) }
  $$(s) { return [...this.el.querySelectorAll(s)] }
  say(arr) { this.$('.list').innerHTML = arr.join('') }
  get on() { return this.live && G.motion }
  wait(ms) { return this.live ? new Promise(r => setTimeout(r, ms / G.speed)) : null }

  /** 从 from 动到 to,停在 to。新动效关掉时直接到位,就是现在的硬切 */
  mv(el, from, to, sp = 'spatial', delay = 0) {
    if (!el) return
    Object.assign(el.style, to)
    if (!this.on) return
    const s = SPRING[sp]
    return el.animate([from, to], { duration: s.ms / G.speed, easing: s.ease, delay: delay / G.speed, fill: 'backwards' }).finished.catch(() => {})
  }
  /** 改完布局,让受影响的元素从旧位置滑到新位置(Compose 里是 animateItem / animateBounds) */
  async flip(els, change, sp = 'spatial') {
    const k = this.k, old = new Map(els.map(e => [e, e.getBoundingClientRect()]))
    change()
    for (const [e, a] of old) {
      if (!e.isConnected) continue
      const b = e.getBoundingClientRect(), dx = (a.left - b.left) / k, dy = (a.top - b.top) / k
      if (dx || dy) this.mv(e, { transform: `translate(${dx}px,${dy}px)` }, { transform: 'none' }, sp)
    }
  }
  get k() { return this.el.getBoundingClientRect().width / this.el.offsetWidth }
  /** 一行加进消息列表:老的往上让,新的从下面长出来 */
  add(html, sp = 'spatial') {
    const list = this.$('.list'), d = document.createElement('div'); d.innerHTML = html
    const el = d.firstElementChild
    this.flip([...list.children], () => list.append(el), sp)
    this.mv(el, { opacity: 0, transform: 'translateY(24px)' }, { opacity: 1, transform: 'none' }, sp)
    return el
  }
  /** 从一个小块长成整屏(共享容器):裁切从小块的框放到全屏,字不变形 */
  grow(layer, src, show = true) {
    const P = this.el.getBoundingClientRect(), r = src.getBoundingClientRect(), k = this.k
    const small = `inset(${(r.top - P.top) / k}px ${(P.right - r.right) / k}px ${(P.bottom - r.bottom) / k}px ${(r.left - P.left) / k}px round 18px)`, full = 'inset(0px 0px 0px 0px round 0px)'
    layer.style.display = 'block'
    if (show) return Promise.all([this.mv(layer, { clipPath: small }, { clipPath: full }, 'slow'), ...[...layer.children].map(c => this.mv(c, { opacity: 0 }, { opacity: 1 }, 'fade', 60))])
    return Promise.all([this.mv(layer, { clipPath: full, opacity: 1 }, { clipPath: small, opacity: 0 }, 'slow')]).then(() => { layer.style.display = 'none'; layer.style.opacity = 1; layer.style.clipPath = '' })
  }
  panel(sel, open = true) {
    const p = this.$(sel), up = { transform: 'translateY(0px)' }, down = { transform: 'translateY(660px)' }
    this.mv(this.$('.scrim'), { opacity: open ? 0 : .28 }, { opacity: open ? .28 : 0 }, 'fade')
    this.$('.scrim').style.pointerEvents = open ? 'auto' : 'none'
    return this.mv(p, open ? down : up, open ? up : down, 'slow')
  }
  /** 从按钮那儿长出来的菜单;背后不压暗,点别处收起 */
  pop(sel, open = true) {
    const m = this.$(sel), up = { opacity: 1, transform: 'none' }, down = { opacity: 0, transform: 'scale(.86)' }
    this.$('.scrim').style.pointerEvents = open ? 'auto' : 'none'; m.style.pointerEvents = open ? 'auto' : 'none'
    return this.mv(m, open ? down : up, open ? up : down, open ? 'spatial' : 'fast')
  }
  /** 从右边推进来的一页;对话那一页往左让一点 */
  page(title, html, from = 'right') {
    const g = this.$('.page'), h = this.$('.home'); g.style.display = 'block'; g.querySelector('.hdr b').textContent = title; g.querySelector('.bd').innerHTML = html
    if (this.$('.menu').style.opacity === '1') this.pop('.menu', false); this.mv(h, { transform: 'none' }, { transform: 'translateX(-80px)' }, 'slow')
    return this.mv(g, { transform: 'translateX(100%)' }, { transform: 'none' }, 'slow')
  }
  async pageOff() {
    const g = this.$('.page'); this.mv(this.$('.home'), { transform: 'translateX(-80px)' }, { transform: 'none' }, 'slow')
    await this.mv(g, { transform: 'none' }, { transform: 'translateX(100%)' }, 'slow'); g.style.display = 'none'
  }
  toast(t) { const e = this.$('.toast'); e.textContent = t; this.mv(e, { opacity: 0, translate: '0 -12px' }, { opacity: 1, translate: '0 0' }, 'fast'); if (this.live) setTimeout(() => this.mv(e, { opacity: 1 }, { opacity: 0 }, 'fade'), 1500 / G.speed) }
  status(t, off) { this.$('.st').textContent = t; this.$('.hdr .dot').classList.toggle('off', !!off) }

  /** 胶囊里那一行换字:旧的往上走,新的从下面来 */
  async tick() {
    const g = this.gen, w = this.$('.cap .win'), L = ['写周报 · 终端 导出这周的数据', '整理下载目录 · 看图片 认截图里的日期', '写周报 · 翻记录 上周写到哪了', '写周报 · 打字 起草第一段']
    for (let i = 1; this.live && g === this.gen; i++) {
      await this.wait(1700); if (g !== this.gen) return
      const o = w.firstElementChild, n = document.createElement('span'); n.textContent = L[i % L.length]; w.append(n)
      this.mv(n, { transform: 'translateY(20px)', opacity: 0 }, { transform: 'none', opacity: 1 })
      this.mv(o, { transform: 'none', opacity: 1 }, { transform: 'translateY(-20px)', opacity: 0 }); setTimeout(() => o.remove(), 300 / G.speed)
    }
  }
  async wave() {
    const g = this.gen, bars = this.$$('.wave i')
    bars.forEach((b, i) => { b.style.height = 10 + 26 * Math.abs(Math.sin(i * 1.7)) + 'px' })
    while (this.live && g === this.gen && this.$('.vo').style.display === 'flex') { bars.forEach((b, i) => { b.style.height = 6 + 34 * Math.abs(Math.sin(performance.now() / 260 + i * 1.7)) * (.5 + Math.random() / 2) + 'px' }); await this.wait(70) }
  }
  /** 审批卡收走,输入框和「现在」条回来 */
  undeck() {
    this.$('.deck').style.display = 'none'; this.$('.comp').style.display = 'flex'; this.$('.cap').style.display = 'flex'
    const on = DOING.filter(t => !this.no.some(n => t.startsWith(n))); this.$('.cap .win span').textContent = on[0]; this.$('.cap em').textContent = on.length
    this.flip([...this.$('.list').children], () => { this.$('.list').style.paddingBottom = '' })
    for (const e of [this.$('.cap'), this.$('.comp')]) this.mv(e, { transform: 'translateY(30px)', opacity: 0 }, { transform: 'none', opacity: 1 })
  }
  /** 答这一张,换下一张;没有下一张就收走。拒绝往下落,放行往上飞 */
  async answer(ok) {
    const i = this.ai, g = this.gen, old = this.$('.deck').lastElementChild; buzz(ok ? 18 : 25); if (!ok) this.no.push(APPROVALS[i].t)
    if (this.on) await this.mv(old, { transform: 'none', opacity: 1 }, { transform: `translateY(${ok ? -70 : 60}px) scale(.96)`, opacity: 0 }, 'fast')
    if (g !== this.gen) return
    this.toast(ok ? '已放行 · 撤回' : `已拒绝,「${APPROVALS[i].t}」停下了`)
    if (i + 1 < APPROVALS.length) this.mv(this.deck(i + 1), { transform: 'translateY(-12px) scale(.94)' }, { transform: 'none' }, 'spatial'); else this.undeck()
  }
  /** 锁屏上拒绝:不用解锁,那条变成一句结果 */
  lockNo() {
    const n = this.$('.n2'); buzz(25); this.$('.fp').getAnimations().forEach(a => a.cancel()); this.$('.fp').style.opacity = 0
    this.flip([this.$('.n1')], () => { n.innerHTML = '<div class="hd" style="margin:0"><i class="sail"></i>已拒绝,「清一圈缓存」停下了</div>'; n.style.borderColor = 'var(--line)' })
  }
  /** 停下任务:先写「正在停」,停成了再说一句 */
  async halt(b) {
    const g = this.gen; b.textContent = '正在停…'; buzz(25); await this.wait(900); if (g !== this.gen) return
    this.$('.act').style.display = 'none'; this.$('.nowbox').style.display = 'none'; this.$('.detail .did').textContent = '已停下 · 做了 7 步'; this.toast('停下了,做好的部分还在')
  }
  fresh() { this.pop('.menu', false); this.say([]); this.toast('重新开始了,原来那段在「会话」里') }
  /** 审批卡盖住输入框的位置;后面那张露一条边 */
  deck(i) {
    this.ai = i
    const d = this.$('.deck'), n = APPROVALS.length; d.style.display = 'block'; this.$('.comp').style.display = 'none'
    d.innerHTML = (i + 1 < n ? `<div class="ap back" style="transform:translateY(-12px) scale(.94)"></div>` : '') + card(APPROVALS[i], i + 1, n); d.lastElementChild.style.position = 'relative'
    return d.lastElementChild
  }
  /** 一段字按词浮出来(流式回复) */
  async stream(el, text) {
    const g = this.gen
    for (const w of text.match(/.{1,3}/g)) { const s = document.createElement('span'); s.textContent = w; el.append(s); this.mv(s, { opacity: 0 }, { opacity: 1 }, 'fade'); if (this.live) await this.wait(45); if (g !== this.gen) return }
  }
}
