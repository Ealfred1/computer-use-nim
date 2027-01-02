// argv: "list", app, filter, limit  or  "focus", app, id   (app: name, bundle id or "")
// An id is "window|tab": the tab's own id in Dia, its position elsewhere.
function run(argv) {
  const known = ['Dia', 'Google Chrome', 'Safari', 'Brave Browser', 'Microsoft Edge'];
  const [action, wanted] = argv;
  const open = n => { try { const a = Application(n); return a.running() ? a : null; } catch (e) { return null; } };
  let app = null;
  for (const n of wanted ? [wanted] : known) if ((app = open(n))) break;
  if (!app) return JSON.stringify({error: wanted ? wanted + ' is not running.' : 'No browser is running.'});
  const name = app.name();
  if (!known.includes(name)) return JSON.stringify({error: 'I can only read tabs in ' + known.join(', ') + '.'});
  const dia = name === 'Dia', safari = name === 'Safari';
  const windows = app.windows();

  if (action === 'focus') {
    const [winId, key] = argv[2].split('|');
    const win = windows.find(w => String(w.id()) === winId);
    if (!win || !key) return JSON.stringify({error: 'No such tab. List the tabs again.'});
    const count = win.tabs.length;
    if (dia) {
      if (!win.tabs.id().map(String).includes(key)) return JSON.stringify({error: 'No such tab. List the tabs again.'});
      app.focus(win.tabs.byId(key));
    } else {
      const i = Number(key);
      if (!(i >= 1 && i <= count)) return JSON.stringify({error: 'No such tab. List the tabs again.'});
      if (safari) win.currentTab = win.tabs[i - 1]; else win.activeTabIndex = i;
      win.index = 1;
    }
    app.activate();
    return JSON.stringify({focused: true, app: name});
  }

  const needle = (argv[2] || '').toLowerCase(), limit = Number(argv[3]) || 100;
  const tabs = [];
  let total = 0, matched = 0;
  windows.forEach((win, n) => {
    let titles, urls;
    // One request per property, not one per tab: windows can hold hundreds.
    try { titles = safari ? win.tabs.name() : win.tabs.title(); urls = win.tabs.url(); } catch (e) { return; }
    const ids = dia ? win.tabs.id() : null;
    let active = null;
    try { active = dia ? String(win.activeTab.id()) : safari ? win.currentTab.index() : win.activeTabIndex(); } catch (e) {}
    titles.forEach((title, i) => {
      total++;
      const url = String(urls[i] || '');
      if (needle && !(String(title || '') + ' ' + url).toLowerCase().includes(needle)) return;
      matched++;
      if (tabs.length >= limit) return;
      const key = dia ? String(ids[i]) : i + 1;
      tabs.push({id: win.id() + '|' + key, window: n + 1, title: String(title || '').slice(0, 120),
                 url: url.slice(0, 200), active: key === active});
    });
  });
  return JSON.stringify({app: name, windows: windows.length, total_tabs: total, matched: matched, tabs: tabs});
}
