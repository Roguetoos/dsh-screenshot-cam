// Browser half of dsh-screenshot-cam.
//
// Adds a "截图" pill to the left composer tool row. Clicking it turns on
// screenshot mode: the Host launches a native always-on-top camera widget
// (scripts/widget.ps1) that can be dragged anywhere on the desktop, even out
// of the DSH window, and stays after every screenshot so further shots can be
// taken — one deliberate click per shot, never a burst. Hovering the widget
// for ~2s slides out a red "停止截图" button that ends the mode (or the pill
// itself while active). Each completed snip is long-polled from the Host and
// attached to the originating composer through DSH's own paste route.
window.__ModuleLoader__.load({
  id: 'dsh-screenshot-cam',
  factory(require) {
    const React = require('react')
    const h = React.createElement
    const { useEffect, useRef, useState } = React

    /** Host routes registered by index.js (document-relative, same-origin). */
    const START = 'api/dsh-screenshot-cam.start'
    const NEXT = 'api/dsh-screenshot-cam.next'
    const STOP = 'api/dsh-screenshot-cam.stop'
    /** Composer card wrapper rendered by DSH around each input row. */
    const COMPOSER_CARD = '[data-composer-card]'
    /** How long a screenshot keeps retrying while the composer refuses files. */
    const PASTE_WAIT_MS = 90000
    /** How long one paste attempt may take before it is tried again. */
    const PASTE_TRY_MS = 2000
    /** How long a success / info toast stays. */
    const NOTICE_MS = 2600
    /** Default widget size in DIPs, used to anchor it above the trigger. */
    const WIDGET_W = 66
    const WIDGET_H = 80

    const messageOf = (error) => (error instanceof Error ? error.message : String(error))
    const delay = (ms) => new Promise((resolve) => { setTimeout(resolve, ms) })

    function createStore(initial) {
      let state = initial
      const listeners = new Set()
      return {
        get: () => state,
        set: (patch) => {
          state = { ...state, ...patch }
          for (const listener of [...listeners]) listener()
        },
        subscribe: (listener) => {
          listeners.add(listener)
          return () => { listeners.delete(listener) }
        },
      }
    }

    function useStore(store) {
      const [snapshot, setSnapshot] = useState(() => store.get())
      useEffect(() => {
        setSnapshot(store.get())
        return store.subscribe(() => setSnapshot(store.get()))
      }, [store])
      return snapshot
    }

    const store = createStore({
      mode: null, // null | { sessionId } while screenshot mode is on
      phase: 'idle', // idle | pasting (a snip is being attached to a composer)
      notice: null, // { id, text }
    })
    let noticeTimer = null

    function clearNotice() {
      if (noticeTimer !== null) { clearTimeout(noticeTimer); noticeTimer = null }
      if (store.get().notice !== null) store.set({ notice: null })
    }

    function showNotice(text, ms = NOTICE_MS) {
      if (noticeTimer !== null) clearTimeout(noticeTimer)
      store.set({ notice: { id: Date.now() + Math.random(), text } })
      noticeTimer = setTimeout(() => {
        noticeTimer = null
        store.set({ notice: null })
      }, ms)
    }

    /** sessionId -> { count(), card() } for every mounted composer trigger. */
    const composers = new Map()

    function fileStamp() {
      const now = new Date()
      const pad = (value) => String(value).padStart(2, '0')
      return `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}-${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`
    }

    /** Number of attachment thumbnails currently painted inside a composer card. */
    function tileCount(card) {
      if (card === null || card === undefined) return 0
      const images = card.querySelectorAll('img').length
      const painted = card.querySelectorAll('[style*="background-image"]').length
      return images + painted
    }

    async function waitFor(predicate, timeout) {
      const started = Date.now()
      while (Date.now() - started < timeout) {
        if (predicate()) return true
        await delay(40)
      }
      return predicate()
    }

    /**
     * Hand one file to the composer through DSH's document paste route. A
     * synthetic paste on document.body plus a focusin on the card tells the
     * router which composer asked for the file.
     */
    function pasteInto(card, file) {
      const transfer = new DataTransfer()
      transfer.items.add(file)
      try {
        if (card) card.dispatchEvent(new FocusEvent('focusin', { bubbles: true, composed: true }))
      } catch (error) {
        /* the paste below still reaches the active composer */
      }
      const event = new ClipboardEvent('paste', { clipboardData: transfer, bubbles: true, cancelable: true })
      if (event.clipboardData !== transfer) {
        try {
          Object.defineProperty(event, 'clipboardData', { configurable: true, value: transfer })
        } catch (error) {
          /* some engines keep clipboardData read-only; the constructor value stays */
        }
      }
      document.body.dispatchEvent(event)
    }

    /**
     * Attach the PNG to the composer of `sessionId`, waiting for that composer
     * to be mounted again if the user switched workspaces meanwhile and
     * retrying while a reply is still streaming.
     */
    async function deliver(sessionId, blob) {
      const file = new File([blob], `screenshot-${fileStamp()}.png`, { type: 'image/png' })
      const deadline = Date.now() + PASTE_WAIT_MS
      let tracked = null
      let card = null
      let beforeCount = 0
      let beforeTiles = 0
      let warned = false

      while (Date.now() < deadline) {
        const entry = composers.get(sessionId) || null
        if (entry === null) {
          tracked = null
          await delay(200)
          continue
        }
        if (entry !== tracked) {
          const nextCard = entry.card() || document.querySelector(COMPOSER_CARD)
          if (!nextCard) {
            await delay(200)
            continue
          }
          tracked = entry
          card = nextCard
          beforeCount = entry.count()
          beforeTiles = tileCount(card)
        } else {
          card = entry.card() || document.querySelector(COMPOSER_CARD) || card
        }
        if (!card) {
          tracked = null
          await delay(200)
          continue
        }
        pasteInto(card, file)
        const accepted = await waitFor(
          () => entry.count() > beforeCount || tileCount(card) > beforeTiles,
          PASTE_TRY_MS,
        )
        if (accepted) return true
        if (!warned) {
          warned = true
          showNotice('正在把截图放进输入框…回复结束后会自动插入', 6000)
        }
        await delay(150)
      }
      return false
    }

    // ------------------------------------------------------------ mode pump
    let pumping = false

    /**
     * Keep one long-poll alive while screenshot mode is on. Every PNG the
     * native widget produces arrives here and is inserted into the composer
     * of the current screenshot-mode session. `{ closed: true }` means the
     * red stop button (or the trigger) ended the mode.
     */
    async function pump() {
      if (pumping) return
      pumping = true
      try {
        while (true) {
          const target = store.get().mode
          if (target === null) break
          let response
          try {
            response = await fetch(`${NEXT}?session=${encodeURIComponent(target.sessionId)}`, {
              credentials: 'same-origin',
              cache: 'no-store',
            })
          } catch (error) {
            if (store.get().mode === target) {
              store.set({ mode: null })
              showNotice(`截图服务未响应：${messageOf(error)}`, 4500)
            }
            continue
          }

          if (response.status === 204) continue

          const type = response.headers.get('content-type') || ''
          if (type.includes('application/json')) {
            const body = await response.json().catch(() => null)
            if (body && body.closed === true) {
              // Only the mode this poll was started for ends here; if a new
              // mode was started meanwhile keep polling for it.
              if (store.get().mode === target) {
                store.set({ mode: null })
                showNotice('已停止截图', 1800)
              }
              continue
            }
            await delay(200)
            continue
          }
          if (!response.ok) {
            await delay(400)
            continue
          }

          const blob = await response.blob()
          if (!blob || blob.size === 0) continue

          // Deliver to whichever session screenshot mode currently points at.
          const current = store.get().mode
          const destination = current !== null ? current.sessionId : target.sessionId
          store.set({ phase: 'pasting' })
          try {
            const ok = await deliver(destination, blob)
            if (ok) showNotice('截图已插入输入框', 1600)
            else showNotice('截图已缓存，但输入框暂时没有接收', 5000)
          } finally {
            store.set({ phase: 'idle' })
          }
        }
      } finally {
        pumping = false
      }
    }

    /** DIP coordinates above the trigger where a fresh widget should appear. */
    function anchorFrom(el) {
      if (!el) return null
      const rect = el.getBoundingClientRect()
      const screenX = typeof window.screenX === 'number' ? window.screenX : (window.screenLeft || 0)
      const screenY = typeof window.screenY === 'number' ? window.screenY : (window.screenTop || 0)
      return {
        x: Math.round(screenX + rect.left + rect.width / 2 - WIDGET_W / 2),
        y: Math.round(screenY + rect.top - WIDGET_H - 10),
      }
    }

    async function startMode(sessionId, anchor) {
      clearNotice()
      const params = new URLSearchParams({ session: sessionId })
      if (anchor) {
        params.set('x', String(anchor.x))
        params.set('y', String(anchor.y))
      }
      try {
        const response = await fetch(`${START}?${params.toString()}`, {
          credentials: 'same-origin',
          cache: 'no-store',
        })
        if (!response.ok) throw new Error(`HTTP ${response.status}`)
      } catch (error) {
        showNotice(`无法打开截图浮窗：${messageOf(error)}`, 4500)
        return
      }
      store.set({ mode: { sessionId } })
      showNotice('截图模式已开启：点小相机截图；鼠标停在浮窗上约 2 秒出现红色「停止截图」', 5200)
      void pump()
    }

    async function stopMode() {
      const target = store.get().mode
      if (target === null) return
      store.set({ mode: null })
      try {
        const response = await fetch(STOP, { credentials: 'same-origin', cache: 'no-store' })
        if (!response.ok) throw new Error(`HTTP ${response.status}`)
        showNotice('已停止截图', 1800)
      } catch (error) {
        // The native widget may still be on screen; let the user retry.
        if (store.get().mode === null) store.set({ mode: target })
        showNotice(`停止截图失败：${messageOf(error)}`, 4000)
      }
    }

    // ---------------------------------------------------------------- icons
    const ShotFrameIcon = () => h('svg', {
      viewBox: '0 0 24 24',
      width: 15,
      height: 15,
      fill: 'none',
      stroke: 'currentColor',
      strokeWidth: 1.7,
      strokeLinecap: 'round',
      strokeLinejoin: 'round',
      'aria-hidden': 'true',
    },
      h('path', { d: 'M4 8.2V5.6A1.6 1.6 0 0 1 5.6 4h2.6' }),
      h('path', { d: 'M15.8 4h2.6A1.6 1.6 0 0 1 20 5.6v2.6' }),
      h('path', { d: 'M20 15.8v2.6a1.6 1.6 0 0 1-1.6 1.6h-2.6' }),
      h('path', { d: 'M8.2 20H5.6A1.6 1.6 0 0 1 4 18.4v-2.6' }),
      h('rect', { x: 8, y: 9.1, width: 8, height: 5.8, rx: 1.3 }),
      h('circle', { cx: 12, cy: 12, r: 1.45 }),
    )

    // --------------------------------------------------------------- styles
    const STYLES = `
.dsh-shotcam__trigger{display:inline-flex;align-items:center;gap:6px;flex:none;height:28px;padding:0 10px 0 8px;border:1px solid var(--dsw-alias-border-l1);border-radius:999px;background:var(--dsw-alias-bg-layer-2);color:var(--dsw-alias-label-primary);font:inherit;font-size:12px;line-height:1;cursor:pointer;transition:background .12s ease,color .12s ease,border-color .12s ease}
.dsh-shotcam__trigger:hover{background:var(--dsw-alias-bg-layer-1);color:var(--dsw-alias-brand-primary)}
.dsh-shotcam__trigger:active{transform:translateY(1px)}
.dsh-shotcam__trigger--on,.dsh-shotcam__trigger--on:hover{background:var(--dsw-alias-brand-primary);border-color:transparent;color:#fff}
.dsh-shotcam__trigger-label{white-space:nowrap}
.dsh-shotcam__layer{position:fixed;inset:0;pointer-events:none;z-index:70}
.dsh-shotcam__toast{position:fixed;left:50%;bottom:32px;transform:translateX(-50%);max-width:min(560px,calc(100vw - 32px));padding:8px 14px;border:1px solid var(--dsw-alias-border-l1);border-radius:10px;background:var(--dsw-alias-bg-overlay);color:var(--dsw-alias-label-primary);font-size:12px;line-height:1.5;pointer-events:none;box-shadow:0 12px 30px rgba(0,0,0,.28);animation:dsh-shotcam-toast .14s ease-out}
@keyframes dsh-shotcam-toast{from{opacity:0;transform:translateX(-50%) translateY(4px)}to{opacity:1;transform:translateX(-50%)}}
@media (prefers-reduced-motion: reduce){.dsh-shotcam__toast{animation:none}}
`

    // ---------------------------------------------------------------- views
    function TriggerView(props) {
      const state = useStore(store)
      const buttonRef = useRef(null)
      const liveCount = useRef(0)
      // Attachment ids only arrive after upload; keep the latest count readable
      // from the shared composer adapter.
      const attachmentCount = props.useInput((input) => (
        input && Array.isArray(input.attachmentIds) ? input.attachmentIds.length : 0
      ))
      liveCount.current = Number(attachmentCount) || 0
      const sessionId = typeof props.sessionId === 'string' ? props.sessionId : ''

      useEffect(() => {
        const entry = {
          count: () => liveCount.current,
          card: () => (buttonRef.current && buttonRef.current.closest(COMPOSER_CARD)) || document.querySelector(COMPOSER_CARD),
        }
        composers.set(sessionId, entry)
        return () => {
          if (composers.get(sessionId) === entry) composers.delete(sessionId)
        }
      }, [sessionId])

      const active = state.mode !== null && state.mode.sessionId === sessionId
      const onClick = (event) => {
        event.preventDefault()
        if (active) {
          void stopMode()
          return
        }
        // When mode is already on for another workspace, retarget it here.
        void startMode(sessionId, anchorFrom(buttonRef.current))
      }

      return h('button', {
        ref: buttonRef,
        type: 'button',
        className: active ? 'dsh-shotcam__trigger dsh-shotcam__trigger--on' : 'dsh-shotcam__trigger',
        title: active ? '截图模式已开启，点击停止' : '截图',
        'aria-label': active ? '停止截图' : '截图',
        'aria-pressed': active ? 'true' : 'false',
        onMouseDown: (event) => { event.preventDefault() },
        onClick,
      },
        h(ShotFrameIcon),
        h('span', { className: 'dsh-shotcam__trigger-label' }, active ? '停止截图' : '截图'))
    }

    function OverlayView() {
      const state = useStore(store)
      return h('div', { className: 'dsh-shotcam__layer' },
        state.notice !== null
          ? h('div', { key: state.notice.id, className: 'dsh-shotcam__toast', role: 'status' }, state.notice.text)
          : null)
    }

    // ----------------------------------------------------------------- plugin
    return {
      inject: ['slots'],
      apply(ctx) {
        try {
          const style = document.createElement('style')
          style.dataset.dshScreenshotCam = ''
          style.textContent = STYLES
          document.head.append(style)
          ctx.effect(() => () => { style.remove() }, 'dsh-screenshot-cam: styles')
        } catch (error) {
          console.warn('[dsh-screenshot-cam] styles:', error)
        }
        try {
          ctx.slots.inject('conversation.input.left', () => ctx.slots.register({
            name: 'conversation.input.left',
            id: 'dsh-screenshot-cam.trigger',
            order: 14,
          }, TriggerView))
        } catch (error) {
          console.warn('[dsh-screenshot-cam] trigger slot:', error)
        }
        try {
          ctx.slots.inject('shell.overlay', () => ctx.slots.register({
            name: 'shell.overlay',
            id: 'dsh-screenshot-cam.overlay',
            order: 41,
          }, OverlayView))
        } catch (error) {
          console.warn('[dsh-screenshot-cam] overlay slot:', error)
        }
        ctx.effect(() => () => {
          if (noticeTimer !== null) { clearTimeout(noticeTimer); noticeTimer = null }
          store.set({ mode: null, phase: 'idle', notice: null })
          try {
            fetch(STOP, { credentials: 'same-origin', cache: 'no-store' }).catch(() => {})
          } catch (error) {
            /* best effort */
          }
        }, 'dsh-screenshot-cam: teardown')
      },
    }
  },
})
