import { z } from 'zod';
const uuid = z.uuid();
const integer = z.number().int().safe();
const instant = z.iso.datetime({ precision: 0, offset: true });
export const workout = z.strictObject({
  recordType: z.literal('workout'),
  id: uuid,
  name: z
    .string()
    .min(1)
    .max(80)
    .refine((value) => value.trim().length > 0),
  started: instant,
  ended: instant.optional(),
  restUntil: instant.optional(),
  template: z
    .boolean()
    .describe(
      'Use true for a planned routine. Leave ended and set completion times unset until performed.'
    ),
  exercises: z
    .array(
      z.strictObject({
        id: uuid,
        name: z
          .string()
          .min(1)
          .max(80)
          .refine((value) => value.trim().length > 0),
        paired: z.boolean(),
        demoID: z
          .string()
          .min(1)
          .max(96)
          .regex(/^[A-Za-z0-9_-]+$/u)
          .describe(
            'Optional verified Free Exercise DB directory ID for start and end images, e.g. Air_Bike. Omit if unknown. Custom exercise names are welcome.'
          )
          .optional(),
        sets: z
          .array(
            z.strictObject({
              id: uuid,
              kg: z.number().min(0).max(5000),
              reps: integer.min(1).max(9999),
              warmup: z.boolean(),
              effort: integer.min(1).max(10).optional(),
              completed: instant.optional(),
            })
          )
          .min(1)
          .max(200),
      })
    )
    .max(40),
});
const text = z.string().trim().min(1).max(200);
const detail = z.string().max(200).default('');
const reading = z
  .strictObject({
    id: uuid,
    label: text,
    result: text,
    unit: detail,
    unitless: z.boolean().optional(),
    range: detail,
    specimen: detail,
    method: detail,
    flag: detail,
    page: integer.positive().max(10000),
    sourceCollection: instant.optional(),
    sourceReported: instant.optional(),
    verified: z.literal(true),
  })
  .refine((r) => !!r.unit.trim() || r.unitless === true);
export const labReport = z
  .strictObject({
    recordType: z.literal('labReport'),
    id: uuid,
    patient: text,
    lab: text,
    accession: detail,
    collected: instant,
    timed: z.boolean(),
    zone: z
      .string()
      .max(80)
      .refine((zone) => {
        try {
          new Intl.DateTimeFormat('en', { timeZone: zone });
          return true;
        } catch {
          return false;
        }
      }),
    sourceHash: z
      .string()
      .regex(/^[a-f0-9]{64}$/u)
      .optional(),
    rows: z.array(reading).min(1).max(500),
  })
  .refine((r) => new Set(r.rows.map((row) => row.id.toLowerCase())).size === r.rows.length);
export const healthAccess = z.strictObject({
  recordType: z.literal('healthAccess'),
  id: z.literal('00000000-0000-4000-8000-000000000099'),
  consentRevision: integer.positive(),
  reports: z.boolean(),
  workouts: z.boolean(),
});
const page = z.strictObject({
  cursor: z
    .string()
    .regex(/^\d+:\d+$/u)
    .optional(),
  limit: integer.min(1).max(50).default(20),
});
const version = z.uuid();
const write = z.strictObject({ requestId: uuid, confirm: z.literal(true) });
const remove = write.extend({ id: uuid, expectedVersion: version });
const proposal = z.strictObject({ report: labReport, expectedVersion: version.nullable() });
export const healthInputs = {
  list_workouts: page.extend({
    catalogue: z
      .boolean()
      .optional()
      .describe(
        'Return exercise names and search terms from the built-in catalogue and saved workouts. Filter with exercise.'
      ),
    exercise: text.optional(),
    from: instant.optional(),
    through: instant.optional(),
  }),
  get_workout: z.strictObject({ id: uuid }),
  save_workout: write.extend({ workout, expectedVersion: version.nullable() }),
  delete_workout: remove,
  list_reports: page,
  get_report: z.strictObject({ id: uuid }),
  list_markers: page,
  get_history: page.extend({ marker: text }),
  compare_reports: z.strictObject({ earlier: uuid, later: uuid }),
  stage_report_import: proposal,
  confirm_report_import: proposal.extend({
    ...write.shape,
    preview: z.string().regex(/^[a-f0-9]{64}$/u),
    keepSeparate: z.boolean().default(false),
  }),
  delete_report: remove,
};
