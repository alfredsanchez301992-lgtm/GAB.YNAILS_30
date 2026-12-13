// =====================================================================
//  TaResuelto · Función "calendario"
//  Da el calendario de citas de UNA profesional en formato de calendario
//  (iCalendar). La profesional lo agrega una sola vez a su teléfono
//  (Google Calendar o calendario del iPhone) y las citas se actualizan
//  solas según los clientes vayan reservando o ella las edite.
//
//  Dirección: .../functions/v1/calendario?t=TOKEN_PRIVADO_DE_LA_PROFESIONAL
//  El token sale en su panel (pestaña Calendario). No necesita secretos.
//  En los ajustes de la función: APAGAR "Verify JWT".
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";

const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const SITIO = env("SITIO_URL", "https://prismatic-kashata-bc0e01.netlify.app").replace(/\/$/, "");
const ESTADOS: Record<string, string> = { pendiente: "Pendiente de aceptar", confirmada: "Confirmada", completada: "Completada" };

// "3:00 PM" -> [15, 0]
function hora24(h: string): [number, number] {
  const m = String(h).trim().match(/^(\d{1,2})(?::(\d{2}))?\s*(AM|PM)?$/i);
  if (!m) return [9, 0];
  let x = parseInt(m[1], 10);
  const min = parseInt(m[2] ?? "0", 10), ap = (m[3] ?? "").toUpperCase();
  if (ap === "PM" && x !== 12) x += 12;
  if (ap === "AM" && x === 12) x = 0;
  return [x, min];
}
// República Dominicana = UTC-4 todo el año (sin cambio de horario)
function utc(fecha: string, h: number, min: number, sumarMin = 0) {
  const [y, mo, d] = fecha.split("-").map(Number);
  const t = new Date(Date.UTC(y, mo - 1, d, h + 4, min + sumarMin));
  return t.toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, "");
}
const texto = (s: unknown) => String(s ?? "").replace(/\\/g, "\\\\").replace(/;/g, "\\;").replace(/,/g, "\\,").replace(/\r?\n/g, "\\n");
// Las líneas de iCalendar no deben pasar de 75 bytes
function doblar(linea: string) {
  const out: string[] = []; let actual = "", bytes = 0;
  for (const ch of linea) {
    const b = new TextEncoder().encode(ch).length;
    if (bytes + b > 73) { out.push(actual); actual = " "; bytes = 1; }
    actual += ch; bytes += b;
  }
  out.push(actual);
  return out.join("\r\n");
}

Deno.serve(async (req) => {
  const token = new URL(req.url).searchParams.get("t") ?? "";
  if (!/^[0-9a-f-]{36}$/i.test(token)) return new Response("Enlace no válido", { status: 404 });

  const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false } });
  const { data: pro } = await db.from("perfiles").select("id, nombre, instagram")
    .eq("calendario_token", token).eq("rol", "profesional").maybeSingle();
  if (!pro) return new Response("Enlace no válido", { status: 404 });

  const desde = new Date(Date.now() - 60 * 864e5).toISOString().slice(0, 10);
  const { data: citas } = await db.from("reservas")
    .select("*, perfiles!reservas_cliente_id_fkey(nombre, telefono)")
    .eq("profesional_id", pro.id).in("estado", ["pendiente", "confirmada", "completada"])
    .gte("fecha", desde).order("fecha");

  const ahora = new Date().toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, "");
  const L = [
    "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//TaResuelto//Citas//ES", "CALSCALE:GREGORIAN", "METHOD:PUBLISH",
    "X-WR-CALNAME:" + texto("Citas TaResuelto · " + (pro.instagram || pro.nombre)),
    "X-WR-TIMEZONE:America/Santo_Domingo",
    "REFRESH-INTERVAL;VALUE=DURATION:PT15M", "X-PUBLISHED-TTL:PT15M",
  ];
  for (const c of citas ?? []) {
    const cli = (c.perfiles ?? {}) as { nombre?: string; telefono?: string };
    const personas = (c.personas ?? []) as { nombre: string; servicios: string[] }[];
    const nServ = personas.reduce((t, p) => t + p.servicios.length, 0);
    const duracion = Math.min(Math.max(nServ, 1) * 60, 240);   // 1 hora por servicio, máximo 4
    const [h, m] = hora24(c.hora);
    const lugar = [c.direccion, c.edificio, c.apartamento && "Apto. " + c.apartamento].filter(Boolean).join(", ");
    const detalle = [
      "Estado: " + (ESTADOS[c.estado] ?? c.estado),
      "Cliente: " + (cli.nombre ?? "") + (cli.telefono ? " · " + cli.telefono : ""),
      "Código: " + c.codigo,
      "Servicios:",
      ...personas.map((p) => "- " + (p.nombre === "Titular" ? (cli.nombre ?? "Cliente") : p.nombre) + ": " + p.servicios.join(", ")),
      c.nota ? "Nota: " + c.nota : "",
      c.estado === "pendiente" ? "Acéptala en tu panel: " + SITIO + "/?p=panel" : "Panel: " + SITIO + "/?p=panel",
    ].filter(Boolean).join("\n");
    const titulo = (c.estado === "pendiente" ? "⏳ " : "💅 ") + (cli.nombre ?? "Cita") + " · " + nServ + (nServ === 1 ? " servicio" : " servicios");
    const cambiada = (c.editada_en ?? c.creado_en ?? new Date().toISOString());
    L.push(
      "BEGIN:VEVENT",
      "UID:cita-" + c.id + "@taresuelto",
      "DTSTAMP:" + ahora,
      "LAST-MODIFIED:" + new Date(cambiada).toISOString().replace(/[-:]/g, "").replace(/\.\d{3}/, ""),
      "SEQUENCE:" + Math.floor(new Date(cambiada).getTime() / 1000),
      "DTSTART:" + utc(c.fecha, h, m),
      "DTEND:" + utc(c.fecha, h, m, duracion),
      doblar("SUMMARY:" + texto(titulo)),
      doblar("LOCATION:" + texto(lugar)),
      doblar("DESCRIPTION:" + texto(detalle)),
      "STATUS:" + (c.estado === "pendiente" ? "TENTATIVE" : "CONFIRMED"),
      "BEGIN:VALARM", "ACTION:DISPLAY", "DESCRIPTION:" + texto("Cita en 1 hora"), "TRIGGER:-PT1H", "END:VALARM",
      "END:VEVENT",
    );
  }
  L.push("END:VCALENDAR");

  return new Response(L.join("\r\n") + "\r\n", {
    headers: {
      "Content-Type": "text/calendar; charset=utf-8",
      "Content-Disposition": 'inline; filename="citas-taresuelto.ics"',
      "Cache-Control": "no-cache",
    },
  });
});
