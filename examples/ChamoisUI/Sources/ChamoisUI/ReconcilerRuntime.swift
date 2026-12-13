import Foundation

/// Embedded React-compatible hooks + keyed VNode reconciler running natively in Chamois.
/// Drives Swift `@Observable SwiftUINode` objects directly over `ChamoisSeam` with zero JSON.
enum ReconcilerRuntime {
    static let source: String = #"""
// ChamoisUI Runtime: React-compatible hooks + keyed reconciler over zero-copy SwiftUINode seam.

const __Fragment = "__Fragment";

// Built-in SwiftUI primitive tags (uppercase identifiers so `<VStack>` / `<Text>` work directly in TSX!)
const VStack = "VStack";
const HStack = "HStack";
const ZStack = "ZStack";
const Text = "Text";
const Button = "Button";
const TextField = "TextField";
const Slider = "Slider";
const Toggle = "Toggle";
const Picker = "Picker";
const ScrollView = "ScrollView";
const List = "List";
const Spacer = "Spacer";
const Divider = "Divider";
const ProgressView = "ProgressView";
const Image = "Image";
const RoundedRectangle = "RoundedRectangle";
const Circle = "Circle";
const Sheet = "Sheet";

function __flattenChildren(raw, out) {
  for (let i = 0; i < raw.length; i++) {
    const c = raw[i];
    if (c === null || c === undefined || c === false || c === true) continue;
    if (Array.isArray(c)) {
      __flattenChildren(c, out);
    } else if (typeof c === "object" && c.__vnode === true) {
      out.push(c);
    } else {
      out.push({ __vnode: true, type: "__TextNode", key: null, props: { text: String(c) }, children: [] });
    }
  }
}

function __h(type, props) {
  const rawChildren = [];
  for (let i = 2; i < arguments.length; i++) {
    rawChildren.push(arguments[i]);
  }
  const children = [];
  __flattenChildren(rawChildren, children);
  const p = props || {};
  const key = p.key !== undefined && p.key !== null ? String(p.key) : null;
  return { __vnode: true, type: type, key: key, props: p, children: children };
}

// Reconciler state & hook engine
let __rootComponent = null;
let __rootFiber = null;
let __rootHostNode = null;
let __currentFiber = null;
let __hookIndex = 0;
let __pendingEffects = [];
let __mutationCount = 0;
let __dirty = false;
let __activeAnimation = null;

function __scheduleRender() {
  if (__dirty) return;
  __dirty = true;
  __chamoisFlushRender();
}

function withAnimation(anim, fn) {
  const prev = __activeAnimation;
  __activeAnimation = anim || "spring";
  try {
    fn();
  } finally {
    __activeAnimation = prev;
  }
}

function useState(initial) {
  const fiber = __currentFiber;
  const idx = __hookIndex++;
  if (idx >= fiber.hooks.length) {
    const initVal = typeof initial === "function" ? initial() : initial;
    const hook = { kind: "state", value: initVal };
    hook.setter = function(next) {
      const resolved = typeof next === "function" ? next(hook.value) : next;
      if (Object.is(resolved, hook.value)) return;
      hook.value = resolved;
      __scheduleRender();
    };
    fiber.hooks.push(hook);
  }
  const h = fiber.hooks[idx];
  return [h.value, h.setter];
}

function useRef(initial) {
  const fiber = __currentFiber;
  const idx = __hookIndex++;
  if (idx >= fiber.hooks.length) {
    fiber.hooks.push({ kind: "ref", box: { current: initial } });
  }
  return fiber.hooks[idx].box;
}

function __depsChanged(prev, next) {
  if (!prev || !next || prev.length !== next.length) return true;
  for (let i = 0; i < prev.length; i++) {
    if (!Object.is(prev[i], next[i])) return true;
  }
  return false;
}

function useMemo(factory, deps) {
  const fiber = __currentFiber;
  const idx = __hookIndex++;
  if (idx >= fiber.hooks.length) {
    const val = factory();
    fiber.hooks.push({ kind: "memo", value: val, deps: deps });
    return val;
  }
  const h = fiber.hooks[idx];
  if (__depsChanged(h.deps, deps)) {
    h.value = factory();
    h.deps = deps;
  }
  return h.value;
}

function useCallback(fn, deps) {
  return useMemo(() => fn, deps);
}

function memo(componentFn) {
  return { __memo: true, render: componentFn };
}

function __shallowPropsEqual(a, b) {
  if (a === b) return true;
  if (!a || !b) return false;
  let ka = 0, kb = 0;
  for (const k in a) {
    if (k === "key" || k === "children") continue;
    ka++;
    if (!Object.is(a[k], b[k])) return false;
  }
  for (const k in b) {
    if (k === "key" || k === "children") continue;
    kb++;
  }
  return ka === kb;
}

function useEffect(effect, deps) {
  const fiber = __currentFiber;
  const idx = __hookIndex++;
  if (idx >= fiber.hooks.length) {
    const hook = { kind: "effect", deps: deps, cleanup: null };
    fiber.hooks.push(hook);
    __pendingEffects.push({ hook: hook, effect: effect });
    return;
  }
  const h = fiber.hooks[idx];
  if (deps === undefined || __depsChanged(h.deps, deps)) {
    h.deps = deps;
    __pendingEffects.push({ hook: h, effect: effect });
  }
}

// Fast C-ABI numeric/bool property keys on SwiftUINode (`CH_PIC_FAST_ACCESSOR`, ~9 ns)
const __FAST_NUM_PROPS = {
  spacing: true,
  padding: true,
  paddingH: true,
  paddingV: true,
  cornerRadius: true,
  fontSize: true,
  opacity: true,
  scale: true,
  rotation: true,
  width: true,
  height: true,
  minWidth: true,
  maxWidth: true,
  value: true,
  min: true,
  max: true,
  step: true,
  borderWidth: true,
  shadowRadius: true
};

const __FAST_BOOL_PROPS = {
  isOn: true,
  isPresented: true,
  disabled: true,
  bold: true,
  monospaced: true,
  fillWidth: true,
  fillHeight: true
};

const __EVENT_PROPS = {
  onTap: true,
  onChange: true,
  onSubmit: true,
  onDismiss: true
};

function __applyProps(hostNode, prevProps, nextProps) {
  const prev = prevProps || {};
  const next = nextProps || {};

  // Clear removed props
  for (const k in prev) {
    if (k === "key" || k === "children") continue;
    if (!(k in next)) {
      __mutationCount++;
      if (__EVENT_PROPS[k]) {
        hostNode.clearHandler(k);
      } else if (__FAST_NUM_PROPS[k]) {
        hostNode[k] = NaN;
      } else if (__FAST_BOOL_PROPS[k]) {
        hostNode[k] = false;
      } else {
        hostNode.clearProp(k);
      }
    }
  }

  // Apply added / changed props directly onto the Swift @Observable SwiftUINode!
  for (const k in next) {
    if (k === "key" || k === "children") continue;
    const nv = next[k];
    const pv = prev[k];
    if (Object.is(nv, pv)) continue;

    __mutationCount++;
    if (__EVENT_PROPS[k]) {
      if (typeof nv === "function") {
        hostNode.setHandler(k, nv);
      } else {
        hostNode.clearHandler(k);
      }
    } else if (__FAST_NUM_PROPS[k]) {
      hostNode[k] = typeof nv === "number" ? nv : NaN;
    } else if (__FAST_BOOL_PROPS[k]) {
      hostNode[k] = Boolean(nv);
    } else if (k === "options" && Array.isArray(nv)) {
      hostNode.setStringList(k, nv.join("\u001F"));
    } else if (nv === null || nv === undefined) {
      hostNode.clearProp(k);
    } else {
      hostNode.setStringProp(k, String(nv));
    }
  }
}

function __unmountFiber(fiber) {
  if (!fiber) return;
  if (fiber.hooks) {
    for (let i = 0; i < fiber.hooks.length; i++) {
      const h = fiber.hooks[i];
      if (h.kind === "effect" && typeof h.cleanup === "function") {
        try { h.cleanup(); } catch (_) {}
        h.cleanup = null;
      }
    }
  }
  if (fiber.childFibers) {
    for (let i = 0; i < fiber.childFibers.length; i++) {
      __unmountFiber(fiber.childFibers[i]);
    }
  }
  if (fiber.renderedFiber) {
    __unmountFiber(fiber.renderedFiber);
  }
  if (fiber.hostNode) {
    fiber.hostNode.dispose();
    fiber.hostNode = null;
  }
}

function __collectHostNodes(fiber, out) {
  if (!fiber) return;
  if (fiber.hostNode) {
    out.push(fiber.hostNode);
    return;
  }
  if (fiber.renderedFiber) {
    __collectHostNodes(fiber.renderedFiber, out);
    return;
  }
  if (fiber.childFibers) {
    for (let i = 0; i < fiber.childFibers.length; i++) {
      __collectHostNodes(fiber.childFibers[i], out);
    }
  }
}

function __syncHostChildren(parentHost, childFibers) {
  const desired = [];
  for (let i = 0; i < childFibers.length; i++) {
    __collectHostNodes(childFibers[i], desired);
  }
  // Check if host child list actually changed before mutating Swift array
  const curCount = parentHost.childCount();
  let same = (curCount === desired.length);
  if (same) {
    for (let i = 0; i < desired.length; i++) {
      if (parentHost.childAt(i) !== desired[i]) {
        same = false;
        break;
      }
    }
  }
  if (!same) {
    __mutationCount++;
    parentHost.beginChildren();
    for (let i = 0; i < desired.length; i++) {
      parentHost.pushChild(desired[i]);
    }
    parentHost.commitChildren();
  }
}

function __reconcileChildren(oldFibers, newVNodes) {
  const oldList = oldFibers || [];
  const keyedOld = Object.create(null);
  const unkeyedOld = [];
  for (let i = 0; i < oldList.length; i++) {
    const f = oldList[i];
    if (f.key !== null) {
      keyedOld[f.key] = f;
    } else {
      unkeyedOld.push({ idx: i, fiber: f, used: false });
    }
  }

  const nextFibers = [];
  const reused = Object.create(null);
  let unkeyedCursor = 0;

  for (let i = 0; i < newVNodes.length; i++) {
    const vn = newVNodes[i];
    let match = null;
    if (vn.key !== null) {
      const cand = keyedOld[vn.key];
      if (cand && cand.type === vn.type && !reused[vn.key]) {
        match = cand;
        reused[vn.key] = true;
      }
    } else {
      while (unkeyedCursor < unkeyedOld.length && unkeyedOld[unkeyedCursor].used) {
        unkeyedCursor++;
      }
      if (unkeyedCursor < unkeyedOld.length && unkeyedOld[unkeyedCursor].fiber.type === vn.type) {
        match = unkeyedOld[unkeyedCursor].fiber;
        unkeyedOld[unkeyedCursor].used = true;
        unkeyedCursor++;
      }
    }
    nextFibers.push(__reconcile(match, vn));
  }

  // Unmount any old fibers not reused
  for (const k in keyedOld) {
    if (!reused[k]) __unmountFiber(keyedOld[k]);
  }
  for (let i = 0; i < unkeyedOld.length; i++) {
    if (!unkeyedOld[i].used) __unmountFiber(unkeyedOld[i].fiber);
  }

  return nextFibers;
}

function __extractInlineText(vnode) {
  if (vnode.props && vnode.props.text !== undefined) return String(vnode.props.text);
  if (!vnode.children || vnode.children.length === 0) return "";
  let s = "";
  for (let i = 0; i < vnode.children.length; i++) {
    const ch = vnode.children[i];
    if (ch.type === "__TextNode") {
      s += ch.props.text;
    }
  }
  return s;
}

function __reconcile(oldFiber, vnode) {
  if (!vnode) {
    if (oldFiber) __unmountFiber(oldFiber);
    return null;
  }

  // Function component (including `memo(Component)`)
  const isMemo = typeof vnode.type === "object" && vnode.type !== null && vnode.type.__memo === true;
  if (typeof vnode.type === "function" || isMemo) {
    const renderFn = isMemo ? vnode.type.render : vnode.type;
    let fiber;
    if (oldFiber && oldFiber.type === vnode.type) {
      if (isMemo && __shallowPropsEqual(oldFiber.memoProps, vnode.props)) {
        return oldFiber;
      }
      fiber = oldFiber;
    } else {
      if (oldFiber) __unmountFiber(oldFiber);
      fiber = { type: vnode.type, key: vnode.key, hooks: [], memoProps: null, renderedFiber: null, hostNode: null };
    }
    fiber.memoProps = vnode.props;
    const prevFiber = __currentFiber;
    const prevHookIdx = __hookIndex;
    __currentFiber = fiber;
    __hookIndex = 0;
    const propsWithChildren = Object.assign({}, vnode.props, { children: vnode.children });
    let rendered;
    try {
      rendered = renderFn(propsWithChildren);
    } finally {
      __currentFiber = prevFiber;
      __hookIndex = prevHookIdx;
    }
    const renderedVNode = (rendered && rendered.__vnode) ? rendered : null;
    fiber.renderedFiber = __reconcile(fiber.renderedFiber, renderedVNode);
    return fiber;
  }

  // Fragment
  if (vnode.type === __Fragment) {
    const fiber = (oldFiber && oldFiber.type === __Fragment)
      ? oldFiber
      : (oldFiber && __unmountFiber(oldFiber), { type: __Fragment, key: vnode.key, childFibers: [], hostNode: null });
    fiber.childFibers = __reconcileChildren(fiber.childFibers, vnode.children);
    return fiber;
  }

  // Host SwiftUI primitive node
  let fiber;
  let hostNode;
  if (oldFiber && oldFiber.type === vnode.type && oldFiber.hostNode) {
    fiber = oldFiber;
    hostNode = fiber.hostNode;
  } else {
    if (oldFiber) __unmountFiber(oldFiber);
    hostNode = __chamoisCreateNode(vnode.type);
    __mutationCount++;
    fiber = { type: vnode.type, key: vnode.key, props: null, childFibers: [], hostNode: hostNode };
  }

  // For Text / Button / Toggle with inline text children, pass text directly as a fast string prop
  let effectiveProps = vnode.props;
  let effectiveChildren = vnode.children;
  if (vnode.type === Text || vnode.type === "__TextNode" || vnode.type === Toggle) {
    const allText = vnode.children.length > 0 && vnode.children.every(c => c.type === "__TextNode");
    if (allText) {
      effectiveProps = Object.assign({}, vnode.props, { text: __extractInlineText(vnode) });
      effectiveChildren = [];
    }
  } else if (vnode.type === Button) {
    const allText = vnode.children.length > 0 && vnode.children.every(c => c.type === "__TextNode");
    if (allText) {
      effectiveProps = Object.assign({}, vnode.props, { title: __extractInlineText(vnode) });
      effectiveChildren = [];
    }
  }

  __applyProps(hostNode, fiber.props, effectiveProps);
  fiber.props = effectiveProps;

  fiber.childFibers = __reconcileChildren(fiber.childFibers, effectiveChildren);
  __syncHostChildren(hostNode, fiber.childFibers);
  return fiber;
}

function __runPendingEffects() {
  const batch = __pendingEffects;
  __pendingEffects = [];
  for (let i = 0; i < batch.length; i++) {
    const item = batch[i];
    if (typeof item.hook.cleanup === "function") {
      try { item.hook.cleanup(); } catch (_) {}
      item.hook.cleanup = null;
    }
    const cleanup = item.effect();
    if (typeof cleanup === "function") {
      item.hook.cleanup = cleanup;
    }
  }
}

function __chamoisFlushRender() {
  if (!__rootComponent || !__rootHostNode) return 0;
  __dirty = false;
  __mutationCount = 0;

  const commit = () => {
    const vnode = __h(__rootComponent, null);
    __rootFiber = __reconcile(__rootFiber, vnode);
    __syncHostChildren(__rootHostNode, __rootFiber ? [__rootFiber] : []);
  };

  if (__activeAnimation) {
    __chamoisWithAnimation(__activeAnimation, commit);
  } else {
    commit();
  }

  const count = __mutationCount;
  __runPendingEffects();
  if (__dirty) {
    return count + __chamoisFlushRender();
  }
  return count;
}

function renderRoot(componentFn) {
  if (__rootFiber) {
    __unmountFiber(__rootFiber);
    __rootFiber = null;
  }
  __rootComponent = componentFn;
  __rootHostNode = __chamoisGetRootNode();
  __dirty = true;
  return __chamoisFlushRender();
}

function __chamoisUnmountRoot() {
  if (__rootFiber) {
    __unmountFiber(__rootFiber);
    __rootFiber = null;
  }
  if (__rootHostNode) {
    __rootHostNode.beginChildren();
    __rootHostNode.commitChildren();
  }
  __rootComponent = null;
}
"""#
}
