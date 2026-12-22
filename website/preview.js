// The same download URLs are also usable without JavaScript.
const ua = navigator.userAgent;
const os = /Android/i.test(ua) ? 'android'
  : /Win/i.test(ua) ? 'windows'
  : /Mac/i.test(ua) && !/iPhone|iPad/i.test(ua) && navigator.maxTouchPoints < 2 ? 'mac'
  : /Linux x86_64/i.test(ua) ? 'linux' : null;
const download = document.querySelector('[data-os="' + os + '"]');
if (download) {
  const primary = document.getElementById('primary');
  primary.href = download.href;
  primary.querySelector('span').textContent = 'Download for ' + download.querySelector('span').firstChild.textContent;
}

// Each group of toggle buttons shows the panel of the pressed one.
for (const group of document.querySelectorAll('.tour, .switch')) {
  const options = group.querySelectorAll('button');
  for (const button of options) {
    button.addEventListener('click', () => {
      for (const option of options) {
        option.setAttribute('aria-pressed', option === button);
        document.getElementById(option.getAttribute('aria-controls')).hidden = option !== button;
      }
    });
  }
}

// Five minutes of illustrative activity, sampled every two seconds.
// Each app keeps its color as the metric and rankings change.
const apps = [
  {name: 'Archive', color: '#52d9be'},
  {name: 'Browser', color: '#77a5ff'},
  {name: 'Editor', color: '#b194ff'},
  {name: 'Sync', color: '#ff987e'},
];
const measures = [
  {label: 'CPU usage', unit: '%', max: 100},
  {label: 'Memory in use', unit: ' GB', max: 16},
  {label: 'Busiest GPU engine', unit: '%', max: 100, lines: true},
  {label: 'Disk writes', unit: ' MB/s', max: 120},
  {label: 'Sent and received', unit: ' MB/s', max: 24},
];
const demo = document.getElementById('demo');
const time = document.getElementById('time');
const cursor = document.getElementById('cursor');
const graph = document.getElementById('traces');
const legend = document.getElementById('legend');
const buttons = demo.querySelectorAll('button');
const steps = Number(time.max);
const samples = Array.from({length: steps + 1}, (_, i) => {
  const wave = k => (1 + Math.sin(i * k)) / 2;
  const peak = (at, width) => Math.exp(-(((i - at) / width) ** 2));
  const archive = peak(26, 7) + peak(91, 13) + peak(129, 5);
  const browser = peak(14, 4) + peak(58, 9) + peak(98, 6) + peak(144, 9);
  const editor = peak(44, 5) + peak(71, 5) + peak(93, 7) + peak(121, 8);
  const sync = peak(33, 6) + peak(64, 5) + peak(109, 8);
  return [
    [5 + 36*archive + 5*wave(.35), 7 + 20*browser + 4*wave(.82), 4 + 17*editor + 3*wave(.56), 2 + 11*sync + 2*wave(1.7)],
    [2 + 2*archive, 3.8 + i/110 + browser, 2.8 + .6*wave(.13), .7 + sync],
    [3 + 15*archive, 16 + 62*browser + 6*wave(.9), 9 + 45*editor, 3 + 3*wave(.21)],
    [4 + 85*archive, 2 + 13*browser, 4 + 17*editor, 3 + 25*sync],
    [.3 + wave(.5), 1 + 11*browser, .4 + 2*editor, 1 + 10*sync],
  ];
});

let selected = 0;
let ranked;
function inspect() {
  const i = Number(time.value);
  const metric = measures[selected];
  const values = samples[i][selected];
  // Engine peaks can overlap. They aren't shares of one common capacity.
  const value = metric.lines ? Math.max(...values) : values.reduce((a, b) => a + b);
  const format = number => number.toFixed(1) + metric.unit;
  const clock = '11:' + (20 + Math.floor(i / 30)) + ':' + String(i * 2 % 60).padStart(2, '0');
  cursor.style.left = 100 * i / steps + '%';
  cursor.style.setProperty('--level', 100 * value / metric.max + '%');
  cursor.firstElementChild.textContent = clock;
  cursor.firstElementChild.style.transform = i < 16 ? 'none' : i > steps - 16 ? 'translateX(-100%)' : '';
  document.getElementById('reading').textContent = format(value);
  const details = ranked.map((app, index) => {
    const reading = format(values[app]);
    legend.children[index].lastElementChild.textContent = reading;
    return apps[app].name + ' ' + reading;
  });
  time.setAttribute('aria-valuetext', [clock, metric.label, format(value), ...details].join(', '));
}

function showMetric(index) {
  selected = index;
  const metric = measures[index];
  buttons.forEach((button, i) => button.setAttribute('aria-pressed', i === index));
  document.getElementById('measure').textContent = metric.label;
  const scale = document.getElementById('scale');
  scale.replaceChildren();
  for (let tick = 4; tick >= 0; tick--) {
    const line = document.createElement('div');
    const label = document.createElement('span');
    label.textContent = metric.max * tick / 4 + (metric.unit === '%' ? '%' : '');
    line.append(label);
    scale.append(line);
  }

  const sums = apps.map((_, app) => samples.reduce((sum, row) => sum + row[index][app], 0));
  ranked = apps.map((_, i) => i).sort((a, b) => sums[b] - sums[a]);
  legend.replaceChildren();
  graph.replaceChildren();
  const levels = samples.map(() => 0);
  for (const app of ranked) {
    const item = document.createElement('li');
    const name = document.createElement('span');
    name.textContent = apps[app].name;
    item.style.setProperty('--swatch', apps[app].color);
    item.append(name, document.createElement('b'));
    legend.append(item);

    const points = samples.map((row, i) => {
      levels[i] = row[index][app] + (metric.lines ? 0 : levels[i]);
      return [600 * i / steps, (200 * (1 - levels[i] / metric.max)).toFixed(2)];
    });
    const trace = document.createElementNS(graph.namespaceURI, 'path');
    let path = 'M' + points.join(' L');
    if (metric.lines) {
      trace.setAttribute('stroke', apps[app].color);
      trace.setAttribute('stroke-width', '2.5');
      trace.setAttribute('vector-effect', 'non-scaling-stroke');
    } else {
      path += ' L600,200 L0,200 Z';
      trace.setAttribute('fill', apps[app].color);
    }
    trace.setAttribute('d', path);
    graph.prepend(trace);
  }
  inspect();
}

buttons.forEach((button, index) => button.addEventListener('click', () => showMetric(index)));
time.addEventListener('input', inspect);
time.addEventListener('pointermove', event => {
  if (event.pointerType !== 'mouse') return;
  time.value = Math.round(steps * event.offsetX / time.clientWidth);
  inspect();
});
showMetric(0);
// The performance preview needs JavaScript, so its switch does too.
document.querySelector('.switch').hidden = false;
