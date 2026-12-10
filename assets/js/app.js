// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/to_do"
import topbar from "../vendor/topbar"
import Sortable from "../vendor/sortable.min.js"
import Cropper from "../vendor/cropper.min.js"
import "../vendor/cropper.min.css"

const Hooks = {}

// AvatarCropper: drives the crop flow when a user picks an image.
//
// HEEx structure expected:
//   <div id="avatar-cropper" phx-hook="AvatarCropper">
//     <form phx-change="validate_avatar">
//       <input type="file" name="avatar" data-cropper-output ... />  (live_file_input)
//     </form>
//     <input type="file" data-cropper-input ... />
//     <div data-cropper-stage hidden>
//       <img data-cropper-image />
//       <button data-cropper-cancel />
//       <button data-cropper-save />
//     </div>
//   </div>
//
// On file pick: load into <img>, instantiate Cropper with a square aspect
// ratio, show the stage. On Save: getCroppedCanvas().toBlob → DataTransfer
// → assign to the LiveView upload input → fire `change` (and `input`) so
// LV's auto-upload picks the file up.
Hooks.AvatarCropper = {
  mounted() {
    this.input = this.el.querySelector("[data-cropper-input]")
    this.stage = this.el.querySelector("[data-cropper-stage]")
    this.image = this.el.querySelector("[data-cropper-image]")
    this.cancelBtn = this.el.querySelector("[data-cropper-cancel]")
    this.saveBtn = this.el.querySelector("[data-cropper-save]")

    this.onPick = (e) => {
      const file = e.target.files[0]
      if (!file) return
      const url = URL.createObjectURL(file)
      this.image.src = url
      this.stage.hidden = false
      this.image.onload = () => {
        if (this.cropper) this.cropper.destroy()
        this.cropper = new Cropper(this.image, {
          aspectRatio: 1,
          viewMode: 1,
          // Start with the crop box at 80% so the difference between
          // "selected region" and "rest of image" is obvious.
          autoCropArea: 0.8,
          // Drag-mode "move" lets the user pan the *image* under the crop
          // box; the box itself stays draggable/resizable via its handles.
          dragMode: "move",
          movable: true,
          zoomable: true,
          zoomOnWheel: true,
          zoomOnTouch: true,
          cropBoxMovable: true,
          cropBoxResizable: true,
          toggleDragModeOnDblclick: false,
          responsive: true,
          background: false,
          rotatable: false,
          scalable: false,
        })
      }
    }

    this.onCancel = () => this.reset()

    this.onSave = () => {
      if (!this.cropper) return
      this.cropper.getCroppedCanvas({
        width: 256,
        height: 256,
        imageSmoothingQuality: "high"
      }).toBlob((blob) => {
        const file = new File([blob], "avatar.jpg", {type: "image/jpeg"})
        const dt = new DataTransfer()
        dt.items.add(file)
        // Re-query at save time — LV may have morphed the live_file_input
        // element after a previous upload (the upload ref refreshes), so
        // a reference cached at mount time can be stale.
        const output = this.el.querySelector("[data-cropper-output]")
        output.files = dt.files
        // LiveView's file-input hook listens for `change`; some configs
        // also respond to `input`. Dispatch both for safety — neither
        // fires automatically when files are assigned programmatically.
        output.dispatchEvent(new Event("input", {bubbles: true}))
        output.dispatchEvent(new Event("change", {bubbles: true}))
        this.reset()
      }, "image/jpeg", 0.92)
    }

    this.input.addEventListener("change", this.onPick)
    this.cancelBtn.addEventListener("click", this.onCancel)
    this.saveBtn.addEventListener("click", this.onSave)
  },
  reset() {
    if (this.cropper) {
      this.cropper.destroy()
      this.cropper = null
    }
    this.stage.hidden = true
    this.input.value = ""
    if (this.image.src) URL.revokeObjectURL(this.image.src)
    this.image.src = ""
  },
  destroyed() {
    if (this.cropper) this.cropper.destroy()
    this.input?.removeEventListener("change", this.onPick)
    this.cancelBtn?.removeEventListener("click", this.onCancel)
    this.saveBtn?.removeEventListener("click", this.onSave)
  }
}

// PullToRefresh — drags the page down from the top to reload, the way
// native iOS apps do. Attached to the shell layout via `phx-hook` so it
// runs on every authenticated page. No-op on desktop because touchstart
// never fires.
//
// Constraints:
//   * Only triggers when `<main>` is scrolled to the top (otherwise it
//     fights with normal vertical scrolling).
//   * Threshold of ~70px before "release to refresh" arms.
//   * The indicator is a small fixed banner that slides in from above
//     while the user pulls; opacity tracks the pull distance.
Hooks.PullToRefresh = {
  mounted() {
    const threshold = 70
    let startY = null
    let pulling = false

    const indicator = document.createElement("div")
    indicator.style.cssText =
      "position:fixed;top:env(safe-area-inset-top,0);left:50%;transform:translateX(-50%) translateY(-100%);" +
      "background:#4f46e5;color:#fff;padding:8px 16px;border-radius:0 0 12px 12px;" +
      "font-size:13px;font-weight:500;z-index:9999;pointer-events:none;" +
      "transition:transform 200ms ease,opacity 200ms ease;opacity:0;letter-spacing:0.01em;"
    indicator.textContent = "↓  Pull to refresh"
    document.body.appendChild(indicator)
    this.indicator = indicator

    const mainEl = () => document.querySelector("main")

    this.onTouchStart = (e) => {
      // Only arm at the very top of the scroll area.
      const main = mainEl()
      if (main && main.scrollTop > 0) return
      if (window.scrollY > 0) return
      startY = e.touches[0].clientY
      pulling = false
    }

    this.onTouchMove = (e) => {
      if (startY === null) return
      const dy = e.touches[0].clientY - startY
      if (dy <= 0) return
      pulling = true
      const armed = dy >= threshold
      const lift = Math.min(dy * 0.4, 50) - 50
      indicator.style.transform = `translateX(-50%) translateY(${lift}px)`
      indicator.style.opacity = Math.min(dy / threshold, 1).toFixed(2)
      indicator.textContent = armed ? "↻  Release to refresh" : "↓  Pull to refresh"
    }

    this.onTouchEnd = (e) => {
      if (!pulling) { startY = null; return }
      const endY = e.changedTouches[0]?.clientY ?? startY
      const dy = endY - startY
      if (dy >= threshold) {
        indicator.textContent = "↻  Refreshing…"
        indicator.style.transform = "translateX(-50%) translateY(8px)"
        indicator.style.opacity = "1"
        // Small delay so the user sees the "Refreshing" state.
        setTimeout(() => window.location.reload(), 180)
      } else {
        indicator.style.transform = "translateX(-50%) translateY(-100%)"
        indicator.style.opacity = "0"
      }
      startY = null
      pulling = false
    }

    document.addEventListener("touchstart", this.onTouchStart, {passive: true})
    document.addEventListener("touchmove", this.onTouchMove, {passive: true})
    document.addEventListener("touchend", this.onTouchEnd, {passive: true})
  },
  destroyed() {
    document.removeEventListener("touchstart", this.onTouchStart)
    document.removeEventListener("touchmove", this.onTouchMove)
    document.removeEventListener("touchend", this.onTouchEnd)
    this.indicator?.remove()
  }
}

// EnablePushNotifications — handles the "click to enable lock-screen
// notifications" flow:
//
//   1. On mount, check whether the browser supports the Push API and
//      the user is already subscribed. If yes, stay hidden.
//   2. If not, reveal the row and listen for clicks.
//   3. On click, request notification permission (iOS native prompt),
//      subscribe to PushManager with our VAPID public key, and POST
//      the subscription to /api/push/subscribe.
//
// Element shape (built in lib/to_do_web/components/layouts.ex):
//   <div id="enable-push-notifications" phx-hook="EnablePushNotifications"
//        phx-update="ignore" hidden>
//     <button data-enable-push>Enable lock-screen notifications</button>
//   </div>
Hooks.EnablePushNotifications = {
  async mounted() {
    if (!("serviceWorker" in navigator) || !("PushManager" in window) ||
        !("Notification" in window)) {
      return // browser doesn't support; stay hidden
    }
    const vapid = document.querySelector('meta[name="vapid-public-key"]')?.content
    if (!vapid) return // server hasn't configured VAPID yet

    const reg = await navigator.serviceWorker.ready
    const existing = await reg.pushManager.getSubscription()

    // Already subscribed AND permission is "granted" — nothing to ask.
    if (existing && Notification.permission === "granted") return

    // "denied" — Safari setting → Notifications → blocked. We can't
    // re-prompt; only the user can flip it. Stay hidden.
    if (Notification.permission === "denied") return

    // Reveal the row + wire the button.
    this.el.hidden = false
    this.btn = this.el.querySelector("[data-enable-push]")
    this.onClick = async () => {
      try {
        this.btn.disabled = true
        const perm = await Notification.requestPermission()
        if (perm !== "granted") {
          this.btn.disabled = false
          return
        }
        const sub = existing || await reg.pushManager.subscribe({
          userVisibleOnly: true,
          applicationServerKey: urlBase64ToUint8Array(vapid)
        })
        await postSubscription(sub)
        this.el.hidden = true
      } catch (err) {
        console.warn("Push subscribe failed:", err)
        this.btn.disabled = false
      }
    }
    this.btn.addEventListener("click", this.onClick)
  },
  destroyed() {
    this.btn?.removeEventListener("click", this.onClick)
  }
}

// Helpers used by EnablePushNotifications.

function urlBase64ToUint8Array(s) {
  const padding = "=".repeat((4 - (s.length % 4)) % 4)
  const base64 = (s + padding).replace(/-/g, "+").replace(/_/g, "/")
  const raw = atob(base64)
  const out = new Uint8Array(raw.length)
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i)
  return out
}

async function postSubscription(sub) {
  const json = sub.toJSON()
  const csrf = document.querySelector('meta[name="csrf-token"]')?.content
  const res = await fetch("/api/push/subscribe", {
    method: "POST",
    credentials: "same-origin",
    headers: {
      "Content-Type": "application/json",
      "x-csrf-token": csrf || ""
    },
    body: JSON.stringify({
      endpoint: json.endpoint,
      keys: json.keys
    })
  })
  if (!res.ok) throw new Error("subscribe POST returned " + res.status)
}

Hooks.SortableTasks = {
  mounted() {
    this.sortable = new Sortable(this.el, {
      group: "tasks",
      animation: 150,
      ghostClass: "opacity-40",
      dragClass: "cursor-grabbing",
      handle: "[data-drag-handle]",
      onEnd: (evt) => {
        const toCategoryId = evt.to.dataset.categoryId
        const taskIds = Array.from(evt.to.children).map(el => el.dataset.taskId)
        this.pushEvent("reorder_tasks", {category_id: toCategoryId, task_ids: taskIds})
      }
    })
  },
  destroyed() {
    this.sortable && this.sortable.destroy()
  }
}

// SortableListTasks — drag-reorder tasks in the smart-list LIST view.
// The list LV doesn't yet have a server-side concept of inter-board
// reordering, so each scope (today/upcoming/anytime/waiting) maintains
// its own ordering. On drag end we push the full ordered task_ids
// array; the server rewrites the user's TaskListPosition rows for that
// scope from the array.
Hooks.SortableListTasks = {
  mounted() {
    this.sortable = new Sortable(this.el, {
      animation: 150,
      ghostClass: "opacity-40",
      dragClass: "cursor-grabbing",
      handle: "[data-list-drag-handle]",
      onEnd: () => {
        const ids = Array.from(this.el.children)
          .map((el) => el.dataset.taskId)
          .filter(Boolean)
        this.pushEvent("reorder_list_tasks", {scope: this.el.dataset.scope, task_ids: ids})
      }
    })
  },
  destroyed() {
    this.sortable && this.sortable.destroy()
  }
}

// SortablePlan — drag-reorder the Planned section on Today. Pushes the
// full ordered task_ids; the server rewrites task_plans.position for
// the day.
Hooks.SortablePlan = {
  mounted() {
    this.sortable = new Sortable(this.el, {
      animation: 150,
      ghostClass: "opacity-40",
      dragClass: "cursor-grabbing",
      handle: "[data-plan-drag-handle]",
      onEnd: () => {
        const ids = Array.from(this.el.children)
          .map((el) => el.dataset.taskId)
          .filter(Boolean)
        this.pushEvent("reorder_plan", {task_ids: ids})
      }
    })
  },
  destroyed() {
    this.sortable && this.sortable.destroy()
  }
}

// KeepScroll — holds a horizontally scrolling region (a kanban board) where
// the user left it across LiveView patches.
//
// A patch can reset scrollLeft without anyone asking: morphdom re-inserts
// (appendChild) keyed elements when a sibling appears ahead of them, and an
// element that leaves and re-enters the DOM comes back at scrollLeft 0, as do
// its descendants. So the position is remembered from real scroll events
// only, and put back right after every patch. It is deliberately NOT read in
// beforeUpdate: by then an ancestor may already have been moved and the
// value is the reset 0, not where the user was. `phx:update` fires
// synchronously at the end of each patch, before the browser can paint or
// deliver a scroll event for the reset, so there is no visible jump.
Hooks.KeepScroll = {
  mounted() {
    this.left = this.el.scrollLeft
    this.onScroll = () => { this.left = this.el.scrollLeft }
    this.onPatched = () => this.restore()
    this.el.addEventListener("scroll", this.onScroll, {passive: true})
    document.addEventListener("phx:update", this.onPatched)
  },
  updated() {
    this.restore()
  },
  restore() {
    // If the content got narrower the browser clamps this; the scroll event
    // that follows then records the clamped position.
    if (this.el.scrollLeft !== this.left) this.el.scrollLeft = this.left
  },
  destroyed() {
    this.el.removeEventListener("scroll", this.onScroll)
    document.removeEventListener("phx:update", this.onPatched)
  }
}

// SortableGoals — drag goal cards (by their ⋮⋮ handle) within the Active
// or Paused grid on /goals; pushes the grid's new order.
Hooks.SortableGoals = {
  mounted() {
    this.sortable = new Sortable(this.el, {
      animation: 150,
      ghostClass: "opacity-40",
      dragClass: "cursor-grabbing",
      handle: "[data-goal-drag-handle]",
      onEnd: () => {
        const ids = Array.from(this.el.children)
          .map((el) => el.dataset.goalId)
          .filter(Boolean)
        this.pushEvent("reorder_goals", {goal_ids: ids})
      }
    })
  },
  destroyed() {
    this.sortable && this.sortable.destroy()
  }
}

// QuickAdd — ⌘K / Ctrl+K anywhere opens the capture box (the header "+"
// dispatches `orelle:quick-add` to do the same). Open/closed state is
// held by the LiveComponent; this hook only forwards keys and keeps the
// title input focused while the box is open.
Hooks.QuickAdd = {
  mounted() {
    this.onKey = (e) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "k") {
        e.preventDefault()
        this.pushEventTo(this.el, "open", {})
      } else if (e.key === "Escape" && this.isOpen()) {
        this.pushEventTo(this.el, "close", {})
      }
    }
    this.onOpen = () => this.pushEventTo(this.el, "open", {})
    window.addEventListener("keydown", this.onKey)
    window.addEventListener("orelle:quick-add", this.onOpen)
    // In the note: Enter captures (like the title field), Shift+Enter is a
    // new line. Delegated on the hook root so it survives DOM patches.
    this.onNoteKey = (e) => {
      if (e.key !== "Enter" || e.shiftKey || e.isComposing) return
      const t = e.target
      if (!(t instanceof HTMLTextAreaElement) || !t.matches("[data-quick-add-notes]")) return
      e.preventDefault()
      t.form && t.form.requestSubmit()
    }
    this.el.addEventListener("keydown", this.onNoteKey)
    this.handleEvent("quick-add:focus", () => this.focus())
    // Capture closes the box; confirm it landed with a short toast.
    this.handleEvent("quick-add:captured", ({title}) => this.showToast(title))
  },
  updated() {
    // Every keystroke/blur re-renders the box. Only pull focus to the
    // title when nothing in the box has it — never out of the note.
    if (this.isOpen() && !this.hasFocusWithin()) this.focus()
  },
  modal() {
    return this.el.querySelector("[data-quick-add-modal]")
  },
  isOpen() {
    const m = this.modal()
    return !!m && !m.hidden
  },
  hasFocusWithin() {
    const m = this.modal()
    const a = document.activeElement
    return !!m && !!a && a !== document.body && m.contains(a)
  },
  focus() {
    const input = this.el.querySelector("input[name='item[title]']")
    if (input && document.activeElement !== input) input.focus()
  },
  showToast(title) {
    const toast = this.el.querySelector("[data-quick-add-toast]")
    if (!toast) return
    const t = toast.querySelector("[data-toast-title]")
    if (t) t.textContent = title || ""
    toast.hidden = false
    clearTimeout(this.toastTimer)
    this.toastTimer = setTimeout(() => { toast.hidden = true }, 2500)
  },
  destroyed() {
    clearTimeout(this.toastTimer)
    window.removeEventListener("keydown", this.onKey)
    window.removeEventListener("orelle:quick-add", this.onOpen)
    this.el.removeEventListener("keydown", this.onNoteKey)
  }
}

// InboxKeys — triage keyboard: J/K select, Enter moves (submits the
// triage form so the browser's form handling applies), D discards, T =
// due today, N = no date, 1–5 = effort quick-picks. Ignored while typing.
Hooks.InboxKeys = {
  mounted() {
    this.onKey = (e) => {
      const t = e.target
      const tag = t && t.tagName
      if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || (t && t.isContentEditable)) return
      if (e.metaKey || e.ctrlKey || e.altKey) return
      const k = e.key
      if (k === "Enter") {
        e.preventDefault()
        const form = document.getElementById("triage-form")
        if (form) form.requestSubmit()
        return
      }
      if (["j", "k", "d", "t", "n", "1", "2", "3", "4", "5"].includes(k)) {
        e.preventDefault()
        this.pushEvent("key", {key: k})
      }
    }
    window.addEventListener("keydown", this.onKey)
  },
  destroyed() {
    window.removeEventListener("keydown", this.onKey)
  }
}

Hooks.SmartViewPersist = {
  mounted() {
    this.onClick = (e) => {
      const btn = e.target.closest("[data-view-set]")
      if (btn) localStorage.setItem("smart:view", btn.dataset.viewSet)
    }
    this.el.addEventListener("click", this.onClick)

    const stored = localStorage.getItem("smart:view")
    if (!stored) return
    const current = new URL(location).searchParams.get("view") === "board" ? "board" : "list"
    if (stored !== current) {
      const target = this.el.querySelector(`[data-view-set='${stored}']`)
      if (target) target.click()
    }
  },
  destroyed() {
    this.el.removeEventListener("click", this.onClick)
  }
}

Hooks.SortableCategories = {
  mounted() {
    const scope = this.el.dataset.sortScope
    this.sortable = new Sortable(this.el, {
      animation: 150,
      ghostClass: "opacity-40",
      dragClass: "cursor-grabbing",
      handle: "[data-category-drag-handle]",
      draggable: "[data-category-id]",
      group: scope === "parent" ? "columns" : "groups",
      onEnd: (evt) => {
        const fromScope = evt.from.dataset.sortScope
        const fromScopeId = evt.from.dataset.sortScopeId
        const toScope = evt.to.dataset.sortScope
        const toScopeId = evt.to.dataset.sortScopeId
        const fromIds = Array.from(evt.from.querySelectorAll(":scope > [data-category-id]"))
          .map(el => el.dataset.categoryId)
        const toIds = Array.from(evt.to.querySelectorAll(":scope > [data-category-id]"))
          .map(el => el.dataset.categoryId)

        if (evt.from === evt.to) {
          this.pushEvent("reorder_categories", {scope: toScope, scope_id: toScopeId, category_ids: toIds})
        } else {
          this.pushEvent("move_category", {
            category_id: evt.item.dataset.categoryId,
            from_scope: fromScope,
            from_scope_id: fromScopeId,
            to_scope: toScope,
            to_scope_id: toScopeId,
            from_category_ids: fromIds,
            to_category_ids: toIds
          })
        }
      }
    })
  },
  destroyed() {
    this.sortable && this.sortable.destroy()
  }
}

document.addEventListener("click", (e) => {
  const btn = e.target.closest("[data-due-set]")
  if (!btn) return
  const form = btn.closest("form")
  if (!form) return
  const input = form.querySelector("input[name='task[due_at]']")
  if (!input) return
  const action = btn.dataset.dueSet
  if (action === "clear") {
    input.value = ""
  } else {
    const days = parseInt(action, 10)
    const d = new Date()
    d.setDate(d.getDate() + days)
    d.setHours(17, 0, 0, 0)
    const pad = (n) => String(n).padStart(2, "0")
    input.value = `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`
  }
  input.dispatchEvent(new Event("change", {bubbles: true}))
})

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
// Fallback to long-polling only if the WebSocket hasn't connected after
// 5s (Phoenix default is 2.5s). WebSockets work fine through Fly's edge;
// the fallback was being tripped by slow first connects right after a
// deploy, and phoenix.js remembers the fallback for the rest of the tab
// session — leaving users on a degraded transport for no reason.
const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 5000,
  params: {_csrf_token: csrfToken},
  hooks: {...colocatedHooks, ...Hooks},
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}


// Register the PWA service worker so the app installs cleanly from "Add to
// Home Screen" and the static-asset cache survives spotty connections.
// SW lives at the site root so its scope covers every path.
if ("serviceWorker" in navigator) {
  window.addEventListener("load", () => {
    navigator.serviceWorker
      .register("/sw.js", { scope: "/" })
      .catch((err) => console.warn("SW registration failed:", err))
  })
}
