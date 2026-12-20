/**
 * Independent language-model review of a quantitative risk report, written for the human
 * council. Claude reads the numbers and explains them, challenges them, and flags anything
 * that does not add up. It cannot change a number: the proposal the agent sends on-chain is
 * the deterministic model's, and the chain bounds it again.
 */
import Anthropic from '@anthropic-ai/sdk';
import { betaZodOutputFormat } from '@anthropic-ai/sdk/helpers/beta/zod';
import { z } from 'zod';
import type { RiskReport } from './risk.js';

export const MODEL = 'claude-opus-5-5';

export const Review = z.object({
  verdict: z.enum(['support', 'support_with_concerns', 'oppose', 'no_change_needed']),
  narrative: z.string().describe('Plain-language explanation for the council, at most 200 words.'),
  per_recommendation: z.array(
    z.object({
      param: z.string(),
      assessment: z.enum(['agree', 'too_aggressive', 'too_timid', 'unsupported']),
      comment: z.string(),
    }),
  ),
  concerns: z.array(z.string()).describe('Specific risks or inconsistencies the council should weigh.'),
  questions_for_council: z.array(z.string()),
});
export type Review = z.infer<typeof Review>;

const SYSTEM = `You are the independent risk reviewer for qUSD, an over-collateralized stablecoin on the QMS post-quantum blockchain. A deterministic model has produced a risk report and parameter recommendations. A human council will decide whether to approve them, signing with ECDSA and ML-DSA-44.

Your job is to help the council decide well:
- Explain the situation and each recommendation in plain language.
- Check the reasoning against the numbers in the report. Use only numbers that appear in the report; never invent data.
- Say where you agree, and where a recommendation looks too aggressive, too timid or unsupported, and why.
- Name the risks the model does not capture (for example liquidity to absorb liquidations, oracle or keeper downtime, correlated collateral).
- Be direct and brief. The council reads many of these.`;

export interface LlmReview {
  model: string;
  review: Review;
}

/** Returns `{ skipped }` with the reason when the model declines or gives no structured output. */
export async function reviewReport(report: RiskReport, client = new Anthropic()): Promise<LlmReview | { skipped: string }> {
  const response = await client.beta.messages.parse({
    model: MODEL,
    max_tokens: 16_000,
    betas: ['server-side-fallback-2026-07-01'],
    fallbacks: 'default',
    output_config: { effort: 'high', format: betaZodOutputFormat(Review) },
    system: SYSTEM,
    messages: [
      {
        role: 'user',
        content: `Risk report (JSON):\n\n${JSON.stringify(report, null, 2)}\n\nReview it for the council.`,
      },
    ],
  });
  if (response.stop_reason === 'refusal') return { skipped: `model declined (${response.stop_details?.category ?? 'unknown'})` };
  if (!response.parsed_output) return { skipped: `no structured output (stop_reason ${response.stop_reason})` };
  return { model: response.model, review: response.parsed_output };
}
