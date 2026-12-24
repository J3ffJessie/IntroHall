"use server";

import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { getAttendance } from "@/lib/attendance";
import { friendlyDbError } from "@/lib/db-errors";
import { parseEventProfileForm } from "@/lib/event-profile";
import { fail, type FormState } from "@/lib/form-state";
import { PENDING_CONNECT_COOKIE } from "@/lib/qr";

async function requireActive(slug: string) {
  const data = await getAttendance(slug);
  if (!data?.user) redirect("/join");
  if (!data.active) redirect("/join");
  return { ...data, user: data.user, active: data.active };
}

export async function saveEventProfile(slug: string, _prev: FormState, form: FormData): Promise<FormState> {
  const parsed = parseEventProfileForm(form);
  if (!parsed.success) return fail(parsed.error.issues[0].message);
  const { supabase, user, event, active } = await requireActive(slug);
  const v = parsed.data;

  const { error: accErr } = await supabase.from("accounts")
    .update({ full_name: v.full_name, headline: v.headline, company: v.company }).eq("user_id", user.id);
  if (accErr) return fail(friendlyDbError(accErr));
  const { error: attErr } = await supabase.from("attendees")
    .update({ bio: v.bio, looking_for: v.looking_for, open_to: v.open_to }).eq("id", active.id);
  if (attErr) return fail(friendlyDbError(attErr));
  const { error } = await supabase.rpc("upsert_interests", {
    p_event_id: event.id, p_tag_ids: v.tag_ids, p_custom_labels: v.custom,
  });
  if (error) return fail(friendlyDbError(error));
  // Someone scanned a personal code before joining: finish that connection now.
  const jar = await cookies();
  const pending = jar.get(PENDING_CONNECT_COOKIE)?.value;
  if (pending) {
    jar.delete(PENDING_CONNECT_COOKIE);
    redirect(`/c/${encodeURIComponent(pending)}`);
  }
  redirect("/home");
}

export async function setProfileVisibility(slug: string, visibility: "visible" | "hidden"): Promise<void> {
  const { supabase, active } = await requireActive(slug);
  await supabase.from("attendees").update({ visibility }).eq("id", active.id);
  redirect("/me");
}

/** "New matches" digest push for this event (on by default). */
export async function setMatchDigest(slug: string, on: boolean): Promise<string | null> {
  const { supabase, active } = await requireActive(slug);
  const { error } = await supabase.from("attendees").update({ match_digest: on }).eq("id", active.id);
  return error ? "Couldn't save. Please try again." : null;
}

export async function leaveEvent(slug: string): Promise<void> {
  const { supabase, event } = await requireActive(slug);
  await supabase.rpc("leave_event", { p_event_id: event.id });
  redirect("/");
}

// ---- Connections, blocks, reports (Phase 4). Each RPC re-checks the caller in the database.

export async function sendConnectionRequest(slug: string, attendeeId: string, note: string): Promise<string | null> {
  const { supabase } = await requireActive(slug);
  const { error } = await supabase.rpc("send_request", { p_to_attendee: attendeeId, p_note: note.slice(0, 280) });
  return error ? friendlyDbError(error) : null;
}

export async function respondToRequest(slug: string, requestId: string, accept: boolean): Promise<{ error?: string; conversationId?: string }> {
  const { supabase } = await requireActive(slug);
  const { data, error } = await supabase.rpc("respond_request", { p_request_id: requestId, p_accept: accept });
  return error ? { error: friendlyDbError(error) } : { conversationId: data ?? undefined };
}

export async function withdrawConnectionRequest(slug: string, requestId: string): Promise<string | null> {
  const { supabase } = await requireActive(slug);
  const { error } = await supabase.rpc("withdraw_request", { p_request_id: requestId });
  return error ? friendlyDbError(error) : null;
}

export async function blockAttendee(slug: string, attendeeId: string): Promise<string | null> {
  const { supabase } = await requireActive(slug);
  const { error } = await supabase.rpc("block_attendee", { p_attendee_id: attendeeId });
  return error ? friendlyDbError(error) : null;
}

export async function reportAttendee(slug: string, attendeeId: string, reason: string, messageId?: string): Promise<string | null> {
  const { supabase } = await requireActive(slug);
  const { error } = await supabase.rpc("report_attendee", {
    p_attendee_id: attendeeId, p_reason: reason, p_message_id: messageId,
  });
  return error ? friendlyDbError(error) : null;
}

// ---- Personal connect codes (scan to connect).

export async function rotateConnectCode(slug: string): Promise<{ error?: string; token?: string }> {
  const { supabase, event } = await requireActive(slug);
  const { data, error } = await supabase.rpc("get_connect_token", { p_event_id: event.id, p_rotate: true });
  return error || !data ? { error: error ? friendlyDbError(error) : "Something went wrong. Please try again." } : { token: data };
}

export async function connectWithCode(slug: string, token: string): Promise<{ error?: string; conversationId?: string }> {
  const { supabase } = await requireActive(slug);
  const { data, error } = await supabase.rpc("connect_by_token", { p_token: token });
  return error || !data ? { error: error ? friendlyDbError(error) : "Something went wrong. Please try again." } : { conversationId: data };
}

// ---- Private notes on connections. Allowed after the event too, so only sign-in is checked here.

export async function saveConnectionNote(slug: string, aboutAttendeeId: string, body: string): Promise<string | null> {
  const data = await getAttendance(slug);
  if (!data?.user) redirect("/join");
  const { error } = await data.supabase.rpc("save_connection_note", {
    p_about_attendee: aboutAttendeeId, p_body: body.slice(0, 2000),
  });
  return error ? friendlyDbError(error) : null;
}
