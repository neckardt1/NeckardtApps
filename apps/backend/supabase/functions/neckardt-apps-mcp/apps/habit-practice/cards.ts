import { z } from "zod";
import { ErrorCode, McpError } from "@modelcontextprotocol/sdk/types.js";
import { dataTool, id } from "../../data-tool.ts";

const wording = z.string().regex(/\S/);
const card = z.strictObject({ id, front: wording, back: wording });
const item = z.discriminatedUnion("kind", [
  z.strictObject({ kind: z.literal("fact"), card }),
  z.strictObject({ kind: z.literal("habit"), cue: card, action: card }),
]);

export const cardTools = [
  dataTool("get_cards", "Get your Habit Practice cards, including prompt, answer, pair link, active status and due date. Supply IDs for exact lookup or use next_after to page through the deck.",
    z.strictObject({ ids: z.array(id).min(1).max(100).optional(), after: id.optional(), limit: z.int().min(1).max(100).optional() }),
    { readOnlyHint: true }, args => {
      if (args.ids && (args.after || args.limit))
        throw new McpError(ErrorCode.InvalidParams, "Use IDs or pagination.");
      return args;
    }),
  dataTool("create_cards", "Save approved facts and paired habits. First show the entire batch privately, numbered, with each bold front above its blockquoted back. Wait for explicit approval of that exact wording. Preview again after edits. Include only approved items and keep each pair together. Reuse the same card IDs after an uncertain result. Returns verified saved cards.",
    z.strictObject({ approved_exact_wording: z.literal(true), items: z.array(item).min(1).max(50) }),
    { readOnlyHint: false, destructiveHint: false, idempotentHint: true }, ({ items }) => {
      const cards = items.flatMap(item => item.kind === "fact"
        ? [{ ...item.card, kind: "fact", cue_card_id: null as string | null }]
        : [{ ...item.cue, kind: "habit-recall", cue_card_id: null }, { ...item.action, kind: "habit-action", cue_card_id: item.cue.id }]);
      if (new Set(cards.map(card => card.id.toLowerCase())).size !== cards.length)
        throw new McpError(ErrorCode.InvalidParams, "Each card needs its own stable ID.");
      return { cards };
    }),
  dataTool("get_habit_learning", "Get your saved study sets, distinct progress, recall attempts, new-card limit, first-attempt retention and IDs of cards flagged for rewriting or set aside. Use get_cards for the wording of a listed card.",
    z.strictObject({}), { readOnlyHint: true }),
  dataTool("set_habit_new_limit", "Set the requested limit on new memory cards per Pacific day. A change applies to new sets. Existing reservations are kept.",
    z.strictObject({ limit: z.int().min(0).max(100) }), { readOnlyHint: false, destructiveHint: false, idempotentHint: true }),
  dataTool("review_habit_set", "Inspect the saved memory set with next. In response to the learner’s choice, use ahead with the waiting event, aside with a pending memory event, undo with the last grade event, or finish. Undo restores the previous schedule. The learner reveals and grades cards in Habit Practice.",
    z.strictObject({ round_id: id, operation: z.enum(["next","ahead","aside","undo","finish"]), event_id: id.optional() }),
    { readOnlyHint: false, destructiveHint: true, idempotentHint: true }, args => {
      if ((args.operation === "next" || args.operation === "finish") !== (args.event_id === undefined))
        throw new McpError(ErrorCode.InvalidParams, "Supply the event ID for ahead, aside or undo.");
      return args;
    }),
];
