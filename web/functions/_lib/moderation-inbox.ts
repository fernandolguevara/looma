import { ModerationError, parseSignedEvent } from "./moderation-auth.ts";

export function officialEnvelopes(value: unknown, reporter: string, owner: string) {
  const recipients = [...new Set([reporter, owner])];
  if (!Array.isArray(value) || value.length !== recipients.length) {
    throw new ModerationError(400, "Provide one signed gift wrap for each recipient.");
  }
  const envelopes = value.map(input => {
    const event = parseSignedEvent(input);
    const tags = event.tags.filter(tag => tag[0] === "p");
    if (event.kind !== 1059 || tags.length !== 1 || !recipients.includes(tags[0][1])) {
      throw new ModerationError(400, "Invalid official gift wrap recipient.");
    }
    return { event, recipient: tags[0][1] };
  });
  if (new Set(envelopes.map(envelope => envelope.recipient)).size !== recipients.length) {
    throw new ModerationError(400, "Provide one signed gift wrap for each recipient.");
  }
  return envelopes;
}
