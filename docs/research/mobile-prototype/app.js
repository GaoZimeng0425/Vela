const ASK = [
  { id: 'D1', t: '首页长什么样', d: '决定整个 App 的骨架,先定它。线稿「首页结构」里三种都能点。', o: [
    ['B 对话 + 「现在」条', '进度贴在输入框上,不换页就能看。和 Mac 一致,改动也最省。', 1], ['A 「现在」是首页', '看进度最快;说完话要跳去对话看回复,同一件事出现在两处。'], ['C 底部两个标签', '最常见;多占一条底栏,两边来回切。']] },
  { id: 'D2', t: '语音怎么发出去', d: '单手、走着路时用得最多的动作。', o: [
    ['按住说,松开就发;点一下则写进输入框', '快的那条一个动作,慢的那条能改了再发。', 1], ['一律先写进输入框,看过再点发送', '不会发错,但每次多两下。'], ['松开后倒数 2 秒再发,期间能拦', '不会发错,每次都要等。']] },
  { id: 'D3', t: '锁屏上能不能直接放行', d: '放行等于让 Mac 动手,捡到手机的人也能点到。', o: [
    ['放行要解一次锁(指纹),拒绝不用', '拒绝最坏只是任务停下;放行才需要确认是你。不进 App。', 1], ['两个都不用验', '最快,手机丢了就危险。'], ['只有删除、付款这类才验', '要在 Mac 端先给动作分轻重,现在没有这份分级。']] },
  { id: 'D4', t: '「始终允许」放哪', d: '它管的是以后所有同类动作,手机上容易顺手点到。', o: [
    ['收进卡右上角的「⋯」', '主按钮只剩拒绝和放行,够大、不会误点。', 1], ['和拒绝、放行并排', '和 Mac 一样,少一下;三粒按钮在小屏上都变窄。']] },
  { id: 'D5', t: '停下任务要不要第二道', d: '停了不能接着跑,只能重派。', o: [
    ['按钮就地变成「真的停掉」,再点一下', '不弹框、不换位置。', 1], ['按住 1 秒才停', '一个动作,但要学。'], ['点了就停', '和现在一样。']] },
  { id: 'D6', t: '断线时说的话怎么办', d: '现在会直接丢字,这条无论如何要改。', o: [
    ['先排着,连上就发;超过 10 分钟的先问一声', '不用再说一次,也不会半小时后突然动手。', 1], ['留在输入框,连上后自己点发送', '最保守,容易忘。'], ['一律连上就发', '最省事,隔久了可能已经不想要了。']] },
  { id: 'D7', t: '后台通知怎么放', d: '要及时叫你,就得保持一条连接,Android 要求这时挂一条通知。', o: [
    ['一条通知,有任务时报进度,没任务时折叠成最低优先级', '必须挂的那条变得有用。', 1], ['只在有任务时连着', '通知栏更干净;没任务时 Mac 上新派的活,手机不会知道。']] },
  { id: 'D8', t: '外观', d: '你刚定了 Mac 深浅两种都用 Liquid Glass。', o: [
    ['跟随系统深浅色,浮层用同一种玻璃观感', '和 Mac 一致。你这台是 Android 11,系统不给模糊,现在的模糊一直没生效;要自己做一层,先在这台上试出来、量过不掉帧再铺开。', 1], ['只做深色,把玻璃做好', '省一半调色和验证。'], ['改用 Android 原生的 Material 样子', '最省力,和 Mac 不像一家。']] },
  { id: 'D9', t: '第一批做到哪', d: '分批能早点用上,也好找问题。', o: [
    ['先地基与四条主线:打开、说一句、点个头、看一眼', '最常用的先到极致,其余第二批。', 1], ['一次全做完再给你', '一次换新,等得久,出问题难找。'], ['先把会丢字、不跳转这类毛病修掉,重做慢慢谈', '最快见效,观感不变。和上面两条不冲突,可以同时选。']] },
  { id: 'D10', t: '要不要加新本事', d: '这几样现在没有,要两端一起做,都不在第一批。', o: [
    ['第二批加:从别的 App 分享文字和图片给 Vela、看一眼 Mac 屏幕', '人在外面最缺的两样。看屏幕只在你点的那一刻截一张。', 1], ['只加分享', '不碰屏幕隐私。'], ['都不加', '先把现有的做好。']] },
  { id: 'D11', t: '以哪台手机为准', d: '你现在连着的是 Android 11、90Hz。进度小条、系统返回预览、系统模糊都要更新的系统。', o: [
    ['就以这台为准,新系统的能力当加分', '在你手上先到极致;换手机后自动多出来几样。', 1], ['准备换新手机,按 Android 16 做', '能省掉自己做模糊那层;换之前这台上会差一截。']] },
  { id: 'D12', t: '断开做到哪', d: '现在只有「解除配对」,而且只清手机这边;Mac 上想踢掉一台,只能换令牌,所有手机一起失效。', o: [
    ['手机上能「断开」也能「解除配对」;Mac 上能单独移除某一台', '手机丢了,在 Mac 上点一下就行。要给每台手机一把自己的钥匙,两端一起改。', 1], ['只在手机上做', '改动小。手机丢了,只能换令牌,别的手机都要重扫。']] },
]
const $ = s => document.querySelector(s), pick = {}
let flow = FLOWS[0], step = 0, phone

function fit() { if (innerWidth <= 720) return; const h = $('#stage').clientHeight - 80; $('#phone').style.setProperty('--s', Math.min(1, h / 800)) }
async function go(id, i) {
  const [f, n] = String(id).includes(':') ? id.split(':') : [id, i]
  flow = FLOWS.find(x => x.id === f) || flow; step = Math.max(0, Math.min(+n || 0, flow.steps.length - 1))
  if (typeof id === 'string' && f !== 'home') location.hash = `${f}:${step}`; else history.replaceState(null, '', `?variant=${'BAC'[step]}`)
  draw(); await play(phone, flow, step)
}
async function play(p, f, n) {
  p.reset(); p.live = false
  if (!f.steps[n].alone) for (let j = 0; j < n; j++) await f.steps[j].run(p)
  p.live = p === phone; await f.steps[n].run(p)
}
function draw() {
  const s = flow.steps[step]
  $('#flows').innerHTML = '<h4>先定骨架</h4>' + FLOWS.map((f, i) => `${i === 1 ? '<h4>主要流程</h4>' : i === 5 ? '<h4>其余</h4>' : ''}<button data-go="${f.id}:0" class="${f === flow ? 'on' : ''}">${f.name}<small>${f.steps.length}</small></button>`).join('')
  $('#where').textContent = `${flow.name} ${step + 1} / ${flow.steps.length}`; $('#prev').disabled = !step; $('#next').disabled = step === flow.steps.length - 1
  $('#notes').innerHTML = `<h2>${s.t}${s.rec ? ' <span class="tag">推荐</span>' : ''}</h2><p>${s.d}</p><div class="cmp"><i>现在</i><span>${s.now}</span><i>改后</i><span>${s.next}</span></div>
    <h5>动效</h5><table class="mo">${s.mo.map(([w, k]) => `<tr><td>${w}</td><td>${SPRING[k].name}<br>${SPRING[k].z} / ${SPRING[k].k} · 约 ${SPRING[k].ms} 毫秒</td></tr>`).join('')}</table>
    ${s.hap ? `<h5>触感</h5><p>${s.hap}</p>` : ''}${s.q.length ? '<h5>等你定</h5>' + s.q.map(q => `<button class="qlink" data-ask="${q}">${ASK.find(a => a.id === q).t} →</button>`).join('') : ''}`
}
function mode(m) {
  for (const x of ['play', 'board', 'ask']) { $('#' + x).hidden = x !== m; $(`[data-mode=${x}]`).classList.toggle('on', x === m) }
  if (m === 'board' && !$('#board').innerHTML) for (const f of FLOWS) {
    $('#board').insertAdjacentHTML('beforeend', `<h3>${f.name}</h3><div class="shots">${f.steps.map((s, i) => `<figure><div data-shot="${f.id}:${i}"></div><figcaption>${i + 1}. ${s.t}</figcaption></figure>`).join('')}</div>`)
    f.steps.forEach((s, i) => { const p = new Phone($(`[data-shot="${f.id}:${i}"]`), .45); play(p, f, i) })
  }
  if (m === 'ask') drawAsk()
}
function drawAsk() {
  $('#ask').innerHTML = '<div class="in"><button class="toplay" data-mode="play">← 回到线稿</button>' + ASK.map(q => `<div class="q" id="${q.id}"><h3>${q.id} ${q.t}</h3><p>${q.d}</p>${q.o.map(([t, d, r], i) => `<label><input type="radio" name="${q.id}" value="${i}" ${(pick[q.id] ?? q.o.findIndex(o => o[2])) === i ? 'checked' : ''}><span>${t}${r ? '<span class="rec">推荐</span>' : ''}<small>${d}</small></span></label>`).join('')}</div>`).join('') + '<button id="copy">复制我的选择</button></div>'
}
addEventListener('click', e => {
  const b = e.target.closest('[data-back],[data-ring],[data-yes],[data-no],[data-lockno],[data-halt],[data-fresh],[data-go],[data-mode],[data-motion],[data-speed],[data-ask],[data-shot],[data-tab],#prev,#next,#again,#copy,#menu,.scrim'); if (!b) { if (e.target.closest('#phone button:not([data-mic])')) phone.toast('这一步线稿没画'); return }
  if (b.dataset.shot) { mode('play'); return go(b.dataset.shot) }
  if (b.closest('.ph') && !b.closest('#phone')) return
  if ('yes' in b.dataset) return phone.no.length ? phone.answer(true) : go(`nod:${phone.ai + 1}`)
  if ('no' in b.dataset) return phone.answer(false)
  if ('lockno' in b.dataset) return phone.lockNo()
  if ('halt' in b.dataset) return phone.halt(b)
  if ('fresh' in b.dataset) return phone.fresh()
  if ('ring' in b.dataset) { buzz(8); return b.querySelector('.sw').classList.toggle('on') }
  if ('back' in b.dataset) return phone.pageOff()
  if (b.dataset.go) { $('#flows').classList.remove('open'); return go(b.dataset.go) }
  if (b.dataset.mode) return mode(b.dataset.mode)
  if (b.dataset.ask) { mode('ask'); return $('#' + b.dataset.ask).scrollIntoView({ block: 'center' }) }
  if (b.dataset.tab) return phone.$$('.tabs button').forEach(t => t.classList.toggle('on', t === b)) || (phone.$('.va').style.cssText = b.dataset.tab === '1' ? 'display:block;z-index:6;top:0' : '', phone.$('.dock').style.zIndex = b.dataset.tab === '1' ? 1 : 10)
  for (const k of ['motion', 'speed']) if (b.dataset[k]) { G[k] = k === 'motion' ? b.dataset[k] === '1' : +b.dataset[k]; document.querySelectorAll(`[data-${k}]`).forEach(x => x.classList.toggle('on', x === b)); return go(`${flow.id}:${step}`) }
  if (b.id === 'prev') return go(`${flow.id}:${step - 1}`)
  if (b.id === 'next') return go(`${flow.id}:${step + 1}`)
  if (b.id === 'again') return go(`${flow.id}:${step}`)
  if (b.id === 'menu') return $('#flows').classList.toggle('open')
  if (b.className === 'scrim') { if (['mode', 'menu'].includes(flow.id)) return phone.pop(flow.id === 'mode' ? '.modes' : '.menu', false); return go('look:0') }
  if (b.id === 'copy') { const t = ASK.map(q => `${q.id} ${q.t}:${q.o[+$(`[name=${q.id}]:checked`).value][0]}`).join('\n'); navigator.clipboard.writeText(t).then(() => { b.textContent = '已复制,贴回给我就行' }, () => { b.textContent = '没复制成,直接告诉我编号也行' }) }
})
addEventListener('change', e => { if (e.target.type === 'radio') pick[e.target.name] = +e.target.value })
addEventListener('keydown', e => { if ($('#play').hidden) return; const d = { ArrowRight: 1, ArrowLeft: -1 }[e.key]; if (d) go(`${flow.id}:${step + d}`) })

/* 手势:按住说话、拖面板、从左边缘往回拖。跟手时直接改位置,松手才交给弹簧 */
let drag = null
addEventListener('pointerdown', e => {
  if (!e.target.closest('#phone')) return
  const k = phone.k, r = phone.el.getBoundingClientRect(), x = (e.clientX - r.left) / k
  if (e.target.closest('[data-mic]')) { drag = { kind: 'mic' }; return void go('say:0') }
  if (phone.$('.detail').style.display === 'block' && x < 28) drag = { kind: 'back', x0: e.clientX, el: phone.$('.detail'), k }
  else if (e.target.closest('.panel') && e.clientY - e.target.closest('.panel').getBoundingClientRect().top < 60 * k) drag = { kind: 'panel', y0: e.clientY, el: e.target.closest('.panel'), k, v: 0, y: 0, t: performance.now() }
})
addEventListener('pointermove', e => {
  if (!drag || drag.kind === 'mic') return
  if (drag.kind === 'back') { const q = drag.q = Math.max(0, Math.min(1, (e.clientX - drag.x0) / drag.k / 260)); drag.el.style.transform = `translateX(${q * 60}px) scale(${1 - q * .12})`; drag.el.style.borderRadius = q * 40 + 'px'; drag.el.style.outline = '1.5px solid #1b1b1b'; phone.$('.panel.now').style.transform = 'none' }
  else { const y = Math.max(0, (e.clientY - drag.y0) / drag.k), n = performance.now(); drag.v = (y - drag.y) / Math.max(1, n - drag.t); drag.y = y; drag.t = n; drag.el.style.transform = `translateY(${y}px)` }
})
addEventListener('pointerup', () => {
  const d = drag; drag = null; if (!d) return
  if (d.kind === 'mic') return void go('say:1').then(() => phone.wait(500)).then(() => flow.id === 'say' && step === 1 && go('say:2'))
  if (d.kind === 'back') { if (d.q > .3) return void go('look:1'); return void phone.mv(d.el, { transform: d.el.style.transform }, { transform: 'none' }, 'slow') }
  const shut = d.y > 220 || d.v > .6
  phone.mv(d.el, { transform: `translateY(${d.y}px)` }, { transform: `translateY(${shut ? 660 : 0}px)` }, 'slow'); if (shut) phone.mv(phone.$('.scrim'), { opacity: .28 }, { opacity: 0 }, 'fade')
})
addEventListener('resize', fit)
document.body.insertAdjacentHTML('beforeend', '<button id="menu">流程</button>')
phone = new Phone($('#phone')); fit()
const v = new URLSearchParams(location.search).get('variant')
go(location.hash.length > 1 ? location.hash.slice(1) : `home:${Math.max(0, 'BAC'.indexOf(v))}`)
