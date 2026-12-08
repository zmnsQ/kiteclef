// Spring and bevel/refraction model adapted from bilalgursen/liquid-glass @ 240f035e2157ef829b8855ea11abe10dda4d57c6.
// Copyright (c) 2026 Bilal Abdullah Gürşen. MIT: see liquid-glass.LICENSE.
// No DOM screenshots: the shader reads only a synthetic color field, never UI/video pixels.
// Springs and the rest → pressed lens morph, ported from the hero slider engine.

/** Damped spring toward `target` (omega = speed, zeta = damping ratio; 1 = critical). */
export function stepSpring(s, target, omega, zeta, dt) {
  const d = s.x - target
  if (zeta > 0.9995) {
    const b = s.v + omega * d
    const e = Math.exp(-omega * dt)
    s.x = target + (d + b * dt) * e
    s.v = (s.v - omega * b * dt) * e
  } else {
    const wd = omega * Math.sqrt(1 - zeta * zeta)
    const b = (s.v + zeta * omega * d) / wd
    const e = Math.exp(-zeta * omega * dt)
    const cos = Math.cos(wd * dt)
    const sin = Math.sin(wd * dt)
    const x = (d * cos + b * sin) * e
    s.x = target + x
    s.v = e * wd * (b * cos - d * sin) - zeta * omega * x
  }
  const settled = Math.abs(s.x - target) < 5e-4 * Math.max(1, Math.abs(target)) && Math.abs(s.v) < 0.005
  if (settled) {
    s.x = target
    s.v = 0
  }
  return !settled
}

const PRESS = { omega: 16, zeta: 0.6 };
const VERTEX = `#version 300 es
void main() {
  vec2 c = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
  gl_Position = vec4(c * 2.0 - 1.0, 0.0, 1.0);
}`;
const FRAGMENT = `#version 300 es
precision highp float;
uniform vec2 uSize;
uniform float uPress;
out vec4 outColor;

float lensDistance(vec2 local, vec2 halfSize, float radius) {
  vec2 q = abs(local) - halfSize + radius;
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

float lensHeight(float dist, float bevel) {
  return sqrt(1.0 - pow(1.0 - pow(clamp(-dist / bevel, 0.0, 1.0), 0.7142857142857143), 2.0));
}

vec3 tintField(vec2 uv) {
  // A local procedural backdrop in Kiteclef's red palette, not a snapshot of page contents.
  float coral = 1.0 - smoothstep(0.04, 0.92, length((uv - vec2(0.14, 0.8)) * vec2(0.9, 0.85)));
  float wine = 1.0 - smoothstep(0.05, 0.92, length(uv - vec2(0.9, 0.0)));
  return mix(mix(vec3(0.56, 0.105, 0.14), vec3(0.69, 0.18, 0.12), coral), vec3(0.47, 0.07, 0.15), wine * 0.53);
}

void main() {
  vec2 pos = gl_FragCoord.xy;
  vec2 local = pos - uSize * 0.5;
  vec2 halfSize = uSize * 0.5 - vec2(0.6);
  float radius = halfSize.y;
  float bevel = min(uSize.y * 0.26, 19.0);
  float dist = lensDistance(local, halfSize, radius);
  float dx = lensDistance(local + vec2(1.25, 0.0), halfSize, radius);
  float dy = lensDistance(local + vec2(0.0, 1.25), halfSize, radius);
  vec2 deriv = vec2(dx, dy) - dist;
  vec2 sdfDir = deriv / max(length(deriv), 0.001);
  float edge = 1.0 - smoothstep(0.0, bevel * 0.35, -dist);
  vec2 refr = -sdfDir * mix(3.0, 9.0, clamp(uPress, 0.0, 1.0)) * pow(edge, 1.6);
  vec2 uv = pos / uSize;
  vec3 glass = vec3(tintField(uv + refr / uSize * 1.07).r,
                    tintField(uv + refr / uSize).g,
                    tintField(uv + refr / uSize * 0.93).b);

  float h = lensHeight(dist, bevel);
  vec3 normal = normalize(vec3(-(vec2(lensHeight(dx, bevel), lensHeight(dy, bevel)) - h) * 9.0, 1.0));
  float facing = max(0.0, dot(normal, normalize(vec3(-0.37, 0.63, 0.5))));
  float rim = pow(edge, 2.7) * (0.17 + 0.37 * facing);
  glass += vec3(rim * 0.48, rim * 0.36, rim * 0.30);
  outColor = vec4(clamp(glass, 0.0, 1.0), 1.0 - smoothstep(-0.8, 0.8, dist));
}`;

function createRenderer(canvas) {
  const gl = canvas.getContext('webgl2', {
    alpha: true, antialias: false, depth: false, stencil: false,
    premultipliedAlpha: false, powerPreference: 'low-power', failIfMajorPerformanceCaveat: true,
  });
  if (!gl) return null;
  const makeShader = (type, source) => {
    const shader = gl.createShader(type);
    if (!shader) throw new Error('Glass shader unavailable');
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    if (gl.getShaderParameter(shader, gl.COMPILE_STATUS)) return shader;
    gl.deleteShader(shader);
    throw new Error('Glass shader unavailable');
  };
  const program = gl.createProgram();
  if (!program) return null;
  let vertex, fragment;
  try {
    vertex = makeShader(gl.VERTEX_SHADER, VERTEX);
    fragment = makeShader(gl.FRAGMENT_SHADER, FRAGMENT);
    gl.attachShader(program, vertex);
    gl.attachShader(program, fragment);
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error('Glass linking unavailable');
  } catch {
    gl.deleteProgram(program);
    return null;
  } finally {
    if (vertex) gl.deleteShader(vertex);
    if (fragment) gl.deleteShader(fragment);
  }
  gl.useProgram(program);
  const size = gl.getUniformLocation(program, 'uSize');
  const press = gl.getUniformLocation(program, 'uPress');
  return (context, w, h, amount) => {
    if (gl.isContextLost()) return false;
    if (canvas.width !== w) canvas.width = w;
    if (canvas.height !== h) canvas.height = h;
    gl.viewport(0, 0, w, h);
    gl.uniform2f(size, w, h);
    gl.uniform1f(press, amount);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    context.clearRect(0, 0, w, h);
    context.drawImage(canvas, 0, 0);
    return true;
  };
}

function enhanceButtons() {
  const buttons = [...document.querySelectorAll('button[data-liquid-lens]')];
  if (!buttons.length || !('IntersectionObserver' in window) || !('ResizeObserver' in window)) return;
  const gpu = document.createElement('canvas');
  const render = createRenderer(gpu);
  if (!render) return;

  const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
  const reduceTransparency = matchMedia('(prefers-reduced-transparency: reduce)');
  const contrast = matchMedia('(prefers-contrast: more), (forced-colors: active)');
  const views = new Map();
  let frame = 0;
  let last = null;
  let stopped = false;

  const useFallback = () => {
    if (frame) cancelAnimationFrame(frame);
    frame = 0;
    last = null;
    for (const [button, view] of views) {
      button.classList.remove('liquid-ready');
      view.target = 0;
      view.spring.x = 0;
      view.spring.v = 0;
    }
  };
  const prefersFallback = () => stopped || document.hidden || contrast.matches || reduceTransparency.matches;
  const requestDraw = () => {
    if (!frame && !prefersFallback()) frame = requestAnimationFrame(draw);
  };
  const draw = time => {
    frame = 0;
    if (prefersFallback()) {
      useFallback();
      return;
    }
    const dt = last === null ? 1 / 60 : Math.min((time - last) / 1000, 1 / 30);
    last = time;
    let running = false;
    for (const [button, view] of views) {
      if (!view.visible) continue;
      const bounds = button.getBoundingClientRect();
      if (!bounds.width || !bounds.height) continue;
      const previous = view.spring.x;
      if (reduceMotion.matches) {
        view.spring.x = 0;
        view.spring.v = 0;
      } else {
        running = stepSpring(view.spring, view.target, PRESS.omega, PRESS.zeta, dt) || running;
      }
      const scale = Math.min(devicePixelRatio || 1, 1.5, 640 / bounds.width, 96 / bounds.height);
      const width = Math.max(1, Math.round(bounds.width * scale));
      const height = Math.max(1, Math.round(bounds.height * scale));
      const resized = view.canvas.width !== width || view.canvas.height !== height;
      if (resized) {
        view.canvas.width = width;
        view.canvas.height = height;
      }
      if (!resized && previous === view.spring.x && button.classList.contains('liquid-ready')) continue;
      try {
        if (render(view.ctx, width, height, view.spring.x)) button.classList.add('liquid-ready');
        else button.classList.remove('liquid-ready');
      } catch {
        stopped = true;
        useFallback();
        return;
      }
    }
    if (running) requestDraw();
    else last = null;
  };

  const resize = new ResizeObserver(requestDraw);
  const visibility = new IntersectionObserver(entries => {
    for (const entry of entries) views.get(entry.target).visible = entry.isIntersecting;
    requestDraw();
  });
  gpu.addEventListener('webglcontextlost', () => {
    // Keep the CSS surface for the rest of this page lifetime.
    stopped = true;
    visibility.disconnect();
    resize.disconnect();
    useFallback();
  });
  for (const button of buttons) {
    const canvas = document.createElement('canvas');
    const ctx = canvas.getContext('2d');
    if (!ctx) continue;
    canvas.className = 'liquid-lens';
    canvas.setAttribute('aria-hidden', 'true');
    button.prepend(canvas);
    const view = { canvas, ctx, visible: false, spring: { x: 0, v: 0 }, target: 0 };
    views.set(button, view);
    resize.observe(button);
    visibility.observe(button);
    const press = active => {
      view.target = active && !button.disabled ? 1 : 0;
      requestDraw();
    };
    button.addEventListener('pointerdown', event => {
      if (event.isPrimary && event.button === 0) press(true);
    });
    for (const event of ['pointerup', 'pointercancel', 'pointerleave', 'blur']) {
      button.addEventListener(event, () => press(false));
    }
    for (const event of ['keydown', 'keyup']) {
      button.addEventListener(event, e => {
        if (e.key === ' ' || e.key === 'Enter') press(event === 'keydown');
      });
    }
  }
  for (const pref of [reduceMotion, contrast, reduceTransparency]) {
    pref.addEventListener('change', () => {
      useFallback();
      requestDraw();
    });
  }
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) useFallback();
    else requestDraw();
  });
}

if (typeof document !== 'undefined') {
  // Optional decoration; native buttons still work if WebGL initialization throws.
  try { enhanceButtons(); } catch { /* retain the CSS fallback */ }
}
