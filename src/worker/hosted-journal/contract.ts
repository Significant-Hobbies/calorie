import { z } from 'zod';
import { journalName, recordKind as journalKind } from '../icloud-records';

import {
  type HostedPrincipal,
  type HostedRecord as SharedHostedRecord,
  type NativeRecord as SharedNativeRecord,
  HostedJournalError,
  MAX_PAYLOAD_BYTES,
  MAX_RECORDS,
  byteLength,
  type JournalRecordPolicy,
} from 'significant-hobbies-hub/hosted-journal';
import { describeJournalSchema } from '../icloud-records';

export { HostedJournalError, byteLength };
export type { HostedPrincipal };
const recordKind = journalKind.or(z.literal('workout'));
export type NativeKind = z.infer<typeof recordKind>;
type RecordKind = NativeKind;
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu);
const integer = z.number().int().safe();
const timestamp = z.iso.datetime({ offset: true });
const nutrition = z.looseObject({
  calories: z.number(),
  protein: z.number(),
  carbohydrates: z.number(),
  fat: z.number(),
  fibre: z.number(),
});
const strings = z.array(z.string()).nullish();
// These represent native Codable shapes. MCP has its own narrower mutation schema.
// Historical native values and unknown fields must survive without normalization.
export const nativeSchemas = {
  food: z.looseObject({
    id: uuid,
    recordType: z.literal('food'),
    name: z.string(),
    servingName: z.string(),
    servingGrams: z.number().nullish(),
    nutrients: nutrition,
    isFavorite: z.boolean(),
    isArchived: z.boolean(),
    isCustom: z.boolean(),
    isPackaged: z.boolean().nullish(),
    labels: strings,
    defaultAmount: z.number().nullish(),
    lastUsedAt: timestamp.nullish(),
  }),
  foodEntry: z.looseObject({
    id: uuid,
    recordType: z.literal('foodEntry'),
    foodID: uuid,
    foodName: z.string(),
    meal: z.enum(['Breakfast', 'Lunch', 'Dinner', 'Snack']),
    timestamp,
    servings: z.number(),
    nutrients: nutrition,
    isPackaged: z.boolean().nullish(),
    labels: strings,
  }),
  waterEntry: z.looseObject({
    id: uuid,
    recordType: z.literal('waterEntry'),
    timestamp,
    millilitres: integer,
  }),
  weightEntry: z.looseObject({
    id: uuid,
    recordType: z.literal('weightEntry'),
    date: timestamp,
    kilograms: z.number(),
  }),
  routine: z.looseObject({
    id: uuid,
    recordType: z.literal('routine'),
    name: z.string(),
    period: z.enum(['Morning', 'Evening', 'Either']),
    isArchived: z.boolean(),
  }),
  checkIn: z.looseObject({
    id: uuid,
    recordType: z.literal('checkIn'),
    routineID: uuid,
    date: timestamp,
  }),
  workout: z
    .strictObject({
      recordType: z.literal('workout'),
      id: uuid,
      name: z
        .string()
        .min(1)
        .max(80)
        .refine((value) => value.trim().length > 0),
      started: timestamp,
      ended: timestamp.optional(),
      restUntil: timestamp.optional(),
      template: z.boolean(),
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
            sets: z
              .array(
                z.strictObject({
                  id: uuid,
                  kg: z.number().min(0).max(5000),
                  reps: integer.min(1).max(9999),
                  warmup: z.boolean(),
                  effort: integer.min(1).max(10).optional(),
                  completed: timestamp.optional(),
                })
              )
              .min(1)
              .max(200),
          })
        )
        .max(40),
    })
    .refine((workout) => {
      const sets = workout.exercises.flatMap((exercise) => exercise.sets);
      return (
        sets.length <= 200 &&
        new Set(sets.map((set) => set.id.toLowerCase())).size === sets.length &&
        new Set(workout.exercises.map((exercise) => exercise.id.toLowerCase())).size ===
          workout.exercises.length &&
        (!workout.ended ||
          (!workout.template &&
            Date.parse(workout.ended) >= Date.parse(workout.started) &&
            sets.some((set) => set.completed)))
      );
    }),
  goalCycle: z.looseObject({
    id: uuid,
    recordType: z.literal('goalCycle'),
    kind: z.enum(['cut', 'gain', 'recomposition']),
    goal: z.string(),
    startOn: z.string(),
    endOn: z.string().nullish(),
    calorieRange: z.array(z.number()).nullish(),
    proteinRange: z.array(z.number()).nullish(),
    createdAt: timestamp,
    updatedAt: timestamp,
  }),
  profile: z.looseObject({
    recordType: z.literal('profile'),
    name: z.string(),
    units: z.string().nullish(),
    genderIdentity: z.string().nullish(),
    age: integer.nullish(),
    heightCentimetres: z.number().nullish(),
    weightKilograms: z.number().nullish(),
    goal: z.enum(['Maintain', 'Gradual loss', 'Gradual gain']),
    activity: z.enum(['Light', 'Moderate', 'High']),
    equationProfile: z
      .enum(['Mifflin–St Jeor (−161 constant)', 'Mifflin–St Jeor (+5 constant)'])
      .nullish(),
    manualCalorieTarget: z.number().nullish(),
    manualCalorieRange: z.array(z.number()).nullish(),
    manualMacroTargets: nutrition.nullish(),
    targetWeightKilograms: z.number().nullish(),
    wakeTime: z.string().nullish(),
    sleepHours: z.number().nullish(),
    fastingThresholdHours: integer.nullish(),
    dailyActionOrder: strings,
    dailyActionHidden: strings,
    onboardingComplete: z.boolean().nullish(),
    waterTargetMillilitres: integer,
  }),
  cycleContext: z.looseObject({
    recordType: z.literal('cycleContext'),
    enabled: z.boolean(),
    latestPeriodStart: timestamp.nullish(),
    typicalCycleDays: integer.nullish(),
  }),
  theme: z.looseObject({
    recordType: z.literal('theme'),
    theme: z.enum(['System', 'Light', 'Dark']),
  }),
  dailyNote: z.looseObject({
    recordType: z.literal('dailyNote'),
    date: z.iso.date(),
    text: z.string(),
  }),
} satisfies Record<RecordKind, z.ZodType>;

const nativeKey = z.strictObject({ kind: recordKind, id: z.string().min(1).max(50) });
const payload = z.string().max(MAX_PAYLOAD_BYTES).nullable();
const epoch = z.uuid();
const expectedVersion = z.uuid().nullable();
const nativeRecord = nativeKey.extend({ payload });
export const stageInput = z.strictObject({
  epoch,
  requestId: uuid,
  records: z
    .array(nativeRecord.extend({ sourceModifiedAt: integer }))
    .min(1)
    .max(20),
});
export const nativeCommitInput = z.strictObject({
  epoch,
  requestId: uuid,
  mutations: z.array(nativeRecord.extend({ expectedVersion })).min(1).max(20),
});
export const manifestInput = z.strictObject({
  epoch,
  count: integer.min(3).max(MAX_RECORDS),
  digest: z.string().regex(/^[0-9a-f]{64}$/u),
});
export const changesInput = z.strictObject({
  epoch,
  cursor: integer.nonnegative(),
  limit: integer.min(1).max(20).default(20),
});
export type StageInput = z.infer<typeof stageInput>;
export type NativeCommitInput = z.infer<typeof nativeCommitInput>;
export type ManifestInput = z.infer<typeof manifestInput>;
export type ChangesInput = z.infer<typeof changesInput>;
type NativeRecord = SharedNativeRecord<RecordKind>;
export type HostedRecord = SharedHostedRecord<RecordKind>;

export type HostedToolRequest = {
  epoch: string;
  consentRevision: number;
  scopes: readonly string[];
  tool: string;
  args: unknown;
};

function validateNativeRecord(record: NativeRecord) {
  const id =
    record.kind === 'workout'
      ? uuid.parse(record.id).toLowerCase()
      : journalName(record.kind, record.id).id;
  if (record.id !== id)
    throw new HostedJournalError('invalid_record', 'Use the canonical native record ID.');
  if (record.payload === null) return;
  if (byteLength(record.payload) > MAX_PAYLOAD_BYTES)
    throw new HostedJournalError('invalid_record', 'The native record exceeds the supported size.');
  const data: unknown = JSON.parse(record.payload);
  const parsed = nativeSchemas[record.kind].parse(data) as Record<string, unknown>;
  const embeddedId = record.kind === 'dailyNote' ? parsed.date : parsed.id;
  if (embeddedId !== undefined && String(embeddedId).toLowerCase() !== record.id) {
    throw new HostedJournalError(
      'invalid_record',
      'The native record identity does not match its key.'
    );
  }
}

export const calorieRecordPolicy: JournalRecordPolicy<RecordKind> = {
  validate: validateNativeRecord,
  requiredRecords: (['profile', 'cycleContext', 'theme'] as const).map((kind) => ({
    kind,
    id: journalName(kind).id,
  })),
  canDelete: (kind) => kind === 'workout' || describeJournalSchema(kind).deletable,
};
