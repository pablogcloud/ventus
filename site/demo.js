// The page and checkout work without this optional, local simulation.
(() => {
  'use strict';
  const curves = {
    quiet: [[30,0],[58,0],[72,30],[86,65],[95,100]],
    balanced: [[30,0],[50,10],[65,45],[80,80],[95,100]],
    performance: [[30,20],[45,45],[60,72],[75,95],[95,100]],
    auto: [[30,5],[55,20],[70,50],[85,85],[95,100]],
  };
  const reasons = {
    quiet: 'Quiet · On battery',
    balanced: 'Balanced · Connected to power',
    performance: 'Performance · Game detected',
    auto: 'Apple auto · Monitoring only',
  };
  const demo = document.querySelector('#mac-demo');
  const graph = document.querySelector('#curves');
  const buttons = document.querySelectorAll('[data-profile]');
  const marker = graph.querySelectorAll('circle[data-marker]');
  const label = graph.querySelector('text[data-marker]');
  const fields = document.querySelectorAll('[data-value]');
  const motion = matchMedia('(prefers-reduced-motion: reduce)');
  let profile = 'balanced';
  let temp = 55;
  let t = 0;
  let timer;
  const x = value => 48 + (value - 30) / 70 * 572;
  const y = value => 260 - value / 100 * 240;
  const points = data => data.map(([a,b]) => x(a).toFixed(1) + ',' + y(b).toFixed(1)).join(' ');

  function interpolate() {
    const curve = curves[profile];
    for (let i = 1; i < curve.length; i++) {
      const [a,b] = curve[i - 1];
      const [c,d] = curve[i];
      if (temp <= c) return b + (d - b) * Math.max(0, temp - a) / (c - a);
    }
    return curve[curve.length - 1][1];
  }

  function draw() {
    const percent = interpolate();
    const values = {
      profileName: profile === 'auto' ? 'Apple auto' : profile,
      tempLabel: temp.toFixed(0),
      watts: (22.4 + 1.8 * Math.sin(t * 0.5) + 0.8 * Math.sin(t * 1.2)).toFixed(1),
      fanPct: percent.toFixed(0),
      rpmL: Math.round(1150 + percent * 80 + 45 * Math.sin(t * 0.35)),
      rpmR: Math.round(1150 + percent * 74 + 38 * Math.sin(t * 0.28 + 1)),
      reason: reasons[profile],
    };
    for (const field of fields) {
      const value = String(values[field.dataset.value]);
      if (field.textContent !== value) field.textContent = value;
    }
    for (const dot of marker) {
      dot.setAttribute('cx', x(temp));
      dot.setAttribute('cy', y(percent));
    }
    label.setAttribute('x', x(temp));
    label.setAttribute('y', y(percent) - 18);
  }

  function select(name) {
    profile = name;
    buttons.forEach(button => button.setAttribute('aria-pressed', button.dataset.profile === name));
    const curve = curves[name];
    const upper = curve.map(([a,b]) => [a, Math.min(100, b + 8)]);
    const lower = curve.map(([a,b]) => [a, Math.max(0, b - 8)]).reverse();
    graph.querySelector('polyline').setAttribute('points', points(curve));
    graph.querySelector('polygon').setAttribute('points', points(upper.concat(lower)));
    draw();
  }

  for (const button of buttons) {
    button.disabled = false;
    button.addEventListener('click', () => select(button.dataset.profile));
  }
  const replay = demo.querySelector('[data-replay]');
  replay.hidden = false;
  replay.addEventListener('click', () => {
    t = 0;
    temp = 55;
    select('balanced');
    demo.classList.remove('playing');
    if (!motion.matches) requestAnimationFrame(() => requestAnimationFrame(() => demo.classList.add('playing')));
  });

  const visible = new Set();
  function syncTimer() {
    clearInterval(timer);
    if (document.hidden || motion.matches || !visible.size) return;
    timer = setInterval(() => {
      t += 0.25;
      const load = 0.62 + 0.04 * Math.sin(t * 0.6);
      temp += (35 + load * 58 - interpolate() * 0.5 - temp) * 0.18;
      draw();
    }, 250);
  }
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      if (entry.isIntersecting) visible.add(entry.target);
      else visible.delete(entry.target);
    }
    syncTimer();
  });
  observer.observe(demo);
  observer.observe(graph);
  document.addEventListener('visibilitychange', syncTimer);
  motion.addEventListener('change', syncTimer);
  select('balanced');
  if (!motion.matches) demo.classList.add('playing');
})();
