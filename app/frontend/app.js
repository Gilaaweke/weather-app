// textContent only (never innerHTML), so data from the API cannot inject script.
function fill(table, rows, onClick) {
  table.replaceChildren();
  const header = ["City", "Time", "Temp °C", "Humidity %", "Wind km/h"];
  const values = (r) => [r.city, new Date(r.observed_at).toLocaleString(), r.temperature_c, r.humidity_pct, r.wind_kmh];
  [header, ...rows.map(values)].forEach((cells, i) => {
    const tr = table.insertRow();
    cells.forEach((v) => (tr.insertCell().textContent = v));
    if (i > 0 && onClick) tr.onclick = () => onClick(rows[i - 1].city);
  });
}

async function get(url) {
  const res = await fetch(url);
  if (!res.ok) throw new Error(res.status);
  return res.json();
}

const status = document.getElementById("status");

async function showHistory(city) {
  document.getElementById("title").textContent = `${city}: last 24 hours`;
  fill(document.getElementById("history"), await get(`/api/history?city=${encodeURIComponent(city)}`));
}

async function refresh() {
  try {
    const rows = await get("/api/weather");
    fill(document.getElementById("current"), rows, showHistory);
    status.textContent = rows.length ? "Click a city to see its history." : "No data yet.";
  } catch {
    status.textContent = "Could not load weather data.";
  }
}

refresh();
setInterval(refresh, 60000);
