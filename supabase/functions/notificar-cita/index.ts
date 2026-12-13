// =====================================================================
//  TaResuelto · Función "notificar-cita"
//  Se ejecuta sola cada vez que un cliente crea una cita.
//  Le avisa a la profesional por WhatsApp y por correo.
//  La cita SOLO se acepta desde el panel de la profesional
//  (los mensajes no traen botón para aceptar).
//
//  Secretos que hay que poner en Supabase › Edge Functions › Secrets:
//    GMAIL_USER            correo de Gmail que envía los avisos
//    GMAIL_APP_PASSWORD    "contraseña de aplicación" de ese Gmail (16 letras)
//    WHATSAPP_TOKEN        token de la API de WhatsApp (Meta)
//    WHATSAPP_PHONE_ID     "Phone number ID" del número de TaResuelto en Meta
//    WHATSAPP_TEMPLATE     (opcional) nombre de la plantilla, por defecto: nueva_cita
//    WHATSAPP_LANG         (opcional) idioma de la plantilla, por defecto: es
//    SITIO_URL             (opcional) dirección de la página
//  Si falta un canal, la función manda el otro y sigue funcionando.
// =====================================================================
import { createClient } from "npm:@supabase/supabase-js@2";
import nodemailer from "npm:nodemailer@6";

const env = (k: string, d = "") => Deno.env.get(k) ?? d;
const SITIO = env("SITIO_URL", "https://prismatic-kashata-bc0e01.netlify.app").replace(/\/$/, "");
const PANEL = SITIO + "/?p=panel";

const MESES = ["enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre", "octubre", "noviembre", "diciembre"];
const DIAS = ["domingo", "lunes", "martes", "miércoles", "jueves", "viernes", "sábado"];
function fechaLarga(iso: string) {
  const [y, m, d] = iso.split("-").map(Number);
  return DIAS[new Date(Date.UTC(y, m - 1, d)).getUTCDay()] + " " + d + " de " + MESES[m - 1];
}
const esc = (s: unknown) =>
  String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
const respuesta = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { "Content-Type": "application/json" } });

function numeroWhatsApp(t?: string | null) {
  let d = String(t ?? "").replace(/\D/g, "");
  if (d.length === 10) d = "1" + d;
  return d.length >= 11 ? d : "";
}

async function enviarCorreo(para: string, asunto: string, html: string, texto: string) {
  const user = env("GMAIL_USER"), pass = env("GMAIL_APP_PASSWORD").replace(/\s/g, "");
  if (!user || !pass) return "sin configurar";
  if (!para) return "la profesional no tiene correo";
  const t = nodemailer.createTransport({ host: "smtp.gmail.com", port: 465, secure: true, auth: { user, pass } });
  await t.sendMail({ from: `"TaResuelto" <${user}>`, to: para, subject: asunto, text: texto, html });
  return "enviado";
}

async function enviarWhatsApp(para: string, parametros: string[]) {
  const token = env("WHATSAPP_TOKEN"), phoneId = env("WHATSAPP_PHONE_ID");
  if (!token || !phoneId) return "sin configurar";
  if (!para) return "la profesional no tiene WhatsApp";
  const r = await fetch(`https://graph.facebook.com/v21.0/${phoneId}/messages`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify({
      messaging_product: "whatsapp",
      to: para,
      type: "template",
      template: {
        name: env("WHATSAPP_TEMPLATE", "nueva_cita"),
        language: { code: env("WHATSAPP_LANG", "es") },
        components: [{ type: "body", parameters: parametros.map((text) => ({ type: "text", text })) }],
      },
    }),
  });
  if (!r.ok) throw new Error("WhatsApp " + r.status + ": " + (await r.text()).slice(0, 300));
  return "enviado";
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return respuesta({ ok: true });

  let id: unknown;
  try { const b = await req.json(); id = b?.record?.id ?? b?.id; } catch { /* cuerpo vacío */ }
  if (!id) return respuesta({ ok: false, error: "falta el id de la cita" }, 400);

  const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false } });

  // Se "reserva" el aviso: cada cita se avisa una sola vez, aunque alguien llame la función de nuevo
  const { data: cita, error } = await db.from("reservas")
    .update({ notificada_en: new Date().toISOString() })
    .eq("id", id).is("notificada_en", null).eq("estado", "pendiente")
    .select("*").maybeSingle();
  if (error) return respuesta({ ok: false, error: error.message }, 500);
  if (!cita) return respuesta({ ok: true, omitido: "ya avisada o no existe" });

  const [{ data: pro }, { data: cli }] = await Promise.all([
    db.from("perfiles").select("nombre, correo, whatsapp, telefono").eq("id", cita.profesional_id).maybeSingle(),
    db.from("perfiles").select("nombre").eq("id", cita.cliente_id).maybeSingle(),
  ]);
  if (!pro) return respuesta({ ok: false, error: "la cita no tiene profesional" });

  const nombrePro = String(pro.nombre ?? "").split(" ")[0] || "profesional";
  const nombreCli = cli?.nombre ?? "Un cliente";
  const fecha = fechaLarga(cita.fecha);
  const personas = (cita.personas ?? []) as { nombre: string; servicios: string[] }[];
  const servicios = personas.map((p) => (p.nombre === "Titular" ? nombreCli : p.nombre) + ": " + p.servicios.join(", "));
  const lugar = [cita.direccion, cita.edificio, cita.apartamento && "Apto. " + cita.apartamento].filter(Boolean).join(" · ");

  const asunto = `Nueva cita pendiente · ${fecha}, ${cita.hora} · Código ${cita.codigo}`;
  const texto = `Hola ${nombrePro}:\n\nTienes una nueva solicitud de cita en TaResuelto.\n\n` +
    `Cliente: ${nombreCli}\nFecha: ${fecha}\nHora: ${cita.hora}\nDirección: ${lugar}\n` +
    `Servicios:\n- ${servicios.join("\n- ")}\n` + (cita.nota ? `Nota: ${cita.nota}\n` : "") +
    `Código: ${cita.codigo}\n\nPara aceptarla o rechazarla, entra a tu panel:\n${PANEL}\n\n` +
    `La cita solo queda confirmada cuando la aceptas en el panel.`;
  const html = `<div style="font-family:Arial,sans-serif;max-width:520px;margin:auto;color:#1B2430">
    <h2 style="color:#0B6E6E;margin:0 0 4px">Nueva solicitud de cita</h2>
    <p style="margin:0 0 16px;color:#4A5565">Hola ${esc(nombrePro)}, un cliente quiere reservar contigo.</p>
    <table style="width:100%;border-collapse:collapse;font-size:15px">
      <tr><td style="padding:6px 0;color:#6B7584">Cliente</td><td><b>${esc(nombreCli)}</b></td></tr>
      <tr><td style="padding:6px 0;color:#6B7584">Fecha</td><td><b>${esc(fecha)}</b></td></tr>
      <tr><td style="padding:6px 0;color:#6B7584">Hora</td><td><b>${esc(cita.hora)}</b></td></tr>
      <tr><td style="padding:6px 0;color:#6B7584;vertical-align:top">Dirección</td><td>${esc(lugar)}</td></tr>
      <tr><td style="padding:6px 0;color:#6B7584;vertical-align:top">Servicios</td><td>${servicios.map(esc).join("<br>")}</td></tr>
      ${cita.nota ? `<tr><td style="padding:6px 0;color:#6B7584">Nota</td><td>${esc(cita.nota)}</td></tr>` : ""}
      <tr><td style="padding:6px 0;color:#6B7584">Código</td><td><b>${esc(cita.codigo)}</b></td></tr>
    </table>
    <p style="margin:22px 0"><a href="${PANEL}" style="background:#0B6E6E;color:#fff;text-decoration:none;font-weight:bold;padding:14px 22px;border-radius:12px;display:inline-block">Abrir mi panel para aceptarla</a></p>
    <p style="font-size:13px;color:#6B7584">La cita solo queda confirmada cuando la aceptas en tu panel de TaResuelto.</p>
  </div>`;

  const resultado: Record<string, string> = {};
  const [c, w] = await Promise.allSettled([
    enviarCorreo(pro.correo ?? "", asunto, html, texto),
    // Plantilla "nueva_cita" con 8 datos: profesional, cliente, fecha, hora, dirección, servicios, nota, código
    // (WhatsApp no permite saltos de línea dentro de cada dato)
    enviarWhatsApp(numeroWhatsApp(pro.whatsapp || pro.telefono), [
      nombrePro, nombreCli, fecha, cita.hora, lugar || "—",
      servicios.join("; "), (cita.nota || "Sin nota").replace(/\s+/g, " ").slice(0, 300), cita.codigo,
    ].map((x) => String(x).replace(/[\r\n\t]+/g, " ").replace(/ {4,}/g, " ").trim() || "—")),
  ]);
  resultado.correo = c.status === "fulfilled" ? c.value : "error: " + String(c.reason);
  resultado.whatsapp = w.status === "fulfilled" ? w.value : "error: " + String(w.reason);
  console.log("cita", cita.codigo, resultado);
  return respuesta({ ok: true, cita: cita.codigo, ...resultado });
});
