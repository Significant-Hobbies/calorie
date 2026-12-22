import type { z } from 'zod';
import { round } from '../../lib/recommendations';
import { dateKey } from '../http';
import type { nativeSchemas } from './contract';

type Profile = z.infer<typeof nativeSchemas.profile>;
type Cycle = z.infer<typeof nativeSchemas.goalCycle>;
type Entry = z.infer<typeof nativeSchemas.foodEntry>;
type Food = z.infer<typeof nativeSchemas.food>;
type Nutrients = Pick<
  Food['nutrients'],
  'calories' | 'protein' | 'carbohydrates' | 'fat' | 'fibre'
>;
export type ScoreFood = Pick<Food, 'isArchived'> & { nutrients: Nutrients };

const format = (value: number) => value.toLocaleString('en-US', { maximumFractionDigits: 1 });
const caveat =
  'This tracked score does not assess ingredients, vitamins, minerals, sodium, added sugars, fat quality, dietary variety, or overall health quality.';
const activity = { Light: 1.375, Moderate: 1.55, High: 1.725 };
const adjustment = { Maintain: 0, 'Gradual loss': -250, 'Gradual gain': 250 };
const manualMacroTitle = 'Your manual daily targets';
const macroFields = ({ calories, protein, carbohydrates, fat, fibre }: Nutrients): Nutrients => ({
  calories,
  protein,
  carbohydrates,
  fat,
  fibre,
});

// Keep these formulas aligned with CalorieCore/Calculations.swift and TrackedQuality.swift.
// The public legacy web guidance formulas deliberately differ from the native product.
function calorieTargets(calories: number): Nutrients {
  return {
    calories,
    protein: (calories * 0.25) / 4,
    carbohydrates: (calories * 0.45) / 4,
    fat: (calories * 0.3) / 9,
    fibre: 28,
  };
}
function targetExplanation(profile: Profile) {
  if (profile.manualMacroTargets != null)
    return {
      target: macroFields(profile.manualMacroTargets),
      title: manualMacroTitle,
      detail: 'These values were entered directly. Calorie did not estimate them.',
      isEstimate: false,
    };
  if (profile.manualCalorieTarget != null)
    return {
      target: calorieTargets(profile.manualCalorieTarget),
      title: 'Your manual energy target',
      detail:
        'The energy target was entered directly. Macro ranges use the visible 25/45/30 split.',
      isEstimate: false,
    };
  const { age, heightCentimetres, weightKilograms, equationProfile } = profile;
  if (
    age == null ||
    heightCentimetres == null ||
    weightKilograms == null ||
    equationProfile == null
  )
    return null;
  const resting =
    10 * weightKilograms +
    6.25 * heightCentimetres -
    5 * age +
    (equationProfile.includes('−161') ? -161 : 5);
  const multiplier = activity[profile.activity];
  const delta = adjustment[profile.goal];
  const detail = `Mifflin–St Jeor: resting energy ${Math.round(resting).toLocaleString('en-US')} × ${multiplier} activity, then ${delta >= 0 ? '+' : ''}${delta} kcal for ${profile.goal.toLowerCase()}. This is an estimate, not medical advice.`;
  return {
    target: calorieTargets(Math.max(1200, resting * multiplier + delta)),
    title: 'Estimated daily targets',
    detail,
    isEstimate: true,
  };
}

function positive(value: number | null | undefined) {
  return typeof value === 'number' && Number.isFinite(value) && value > 0 ? value : null;
}
function nonnegative(value: number) {
  return Number.isFinite(value) ? Math.max(0, value) : 0;
}
function factor(value: number, target: number) {
  return Math.min(1, Math.max(0, value / target));
}
function calorieBounds(range: number[] | null | undefined, target: number | null) {
  if (range?.length === 2 && positive(range[0]) && positive(range[1]))
    return [Math.min(...range), Math.max(...range)] as const;
  return target ? ([target, target] as const) : null;
}
function calorieAdherence(calories: number, bounds: readonly [number, number] | null) {
  if (!bounds) return null;
  if (calories < bounds[0]) return factor(calories, bounds[0]);
  return Math.min(1, Math.max(0, 1 - 2 * ((calories - bounds[1]) / bounds[1])));
}

function scoreNutrition(entries: Entry[], foods: ReadonlyMap<string, ScoreFood>) {
  let fallbackCount = 0;
  const nutrients = { calories: 0, protein: 0, carbohydrates: 0, fat: 0, fibre: 0 };
  for (const entry of entries) {
    const food = foods.get(entry.foodID.toLowerCase());
    const useFood = food && !food.isArchived;
    const basis = useFood ? food.nutrients : entry.nutrients;
    const servings = useFood ? nonnegative(entry.servings) : 1;
    if (!useFood) fallbackCount += 1;
    nutrients.calories += nonnegative(basis.calories * servings);
    nutrients.protein += nonnegative(basis.protein * servings);
    nutrients.fibre += nonnegative(basis.fibre * servings);
  }
  return {
    nutrients: {
      ...nutrients,
      calories: round(nutrients.calories, 1),
      protein: round(nutrients.protein, 1),
      fibre: round(nutrients.fibre, 1),
    },
    fallbackCount,
  };
}

type ScoreTargets = {
  calorieRange: number[] | null;
  calorieTarget: number | null;
  proteinTarget: number | null;
  fibreTarget: number | null;
};
function scoreFactors(nutrients: Nutrients, targets: ScoreTargets) {
  const bounds = calorieBounds(targets.calorieRange, positive(targets.calorieTarget));
  const proteinTarget = positive(targets.proteinTarget),
    fibreTarget = positive(targets.fibreTarget);
  const calorieFactor = calorieAdherence(nutrients.calories, bounds);
  const proteinFactor = proteinTarget === null ? null : factor(nutrients.protein, proteinTarget);
  const fibreFactor = fibreTarget === null ? null : factor(nutrients.fibre, fibreTarget);
  const weighted = [
    [calorieFactor, 50],
    [proteinFactor, 30],
    [fibreFactor, 20],
  ] as const;
  const available = weighted.flatMap(([value, weight]) =>
    value === null ? [] : [{ value, weight }]
  );
  const availableWeight = available.reduce((sum, item) => sum + item.weight, 0);
  const score = availableWeight
    ? Math.round(
        (100 * available.reduce((sum, item) => sum + item.value * item.weight, 0)) / availableWeight
      )
    : null;
  return { score, bounds, proteinTarget, fibreTarget, calorieFactor, proteinFactor, fibreFactor };
}

function dailyScoreExplanation(
  nutrients: Nutrients,
  scored: ReturnType<typeof scoreFactors>,
  label: string,
  count: number,
  fallbackCount: number
) {
  const currentCount = count - fallbackCount;
  const provenance = `${currentCount} current-food ${currentCount === 1 ? 'entry' : 'entries'} and ${fallbackCount} logged ${fallbackCount === 1 ? 'fallback' : 'fallbacks'}`;
  const { score, bounds, proteinTarget, fibreTarget, calorieFactor, proteinFactor, fibreFactor } =
    scored;
  if (score === null)
    return `${label} unavailable because no calorie, protein, or fibre targets are available. Resolved ${provenance}. ${caveat}`;
  const omitted = [
    ['calories', calorieFactor],
    ['protein', proteinFactor],
    ['fibre', fibreFactor],
  ]
    .filter(([, val]) => val === null)
    .map(([name]) => name);
  const omission = omitted.length
    ? ` Omitted unavailable ${omitted.join(' and ')} targets and normalized the remaining weights.`
    : '';
  const display = (value: number | null) => (value === null ? 'no target' : `${format(value)}g`);
  const percent = (value: number | null) =>
    value === null ? 'not scored' : `${Math.round(value * 100)}%`;
  const calorieTarget = bounds
    ? `${format(bounds[0])}${bounds[0] === bounds[1] ? '' : `–${format(bounds[1])}`} kcal`
    : 'no target';
  return `${label} ${score}/100: ${format(nutrients.calories)} kcal against ${calorieTarget} (${percent(calorieFactor)}, 50% weight); ${format(nutrients.protein)}g protein against ${display(proteinTarget)} (${percent(proteinFactor)}, 30% weight); ${format(nutrients.fibre)}g fibre against ${display(fibreTarget)} (${percent(fibreFactor)}, 20% weight). Resolved ${provenance}.${omission} ${caveat}`;
}

function dailyScore(
  entries: Entry[],
  foods: ReadonlyMap<string, ScoreFood>,
  targets: ScoreTargets,
  isCurrentDay: boolean
) {
  const { nutrients, fallbackCount } = scoreNutrition(entries, foods);
  const scored = scoreFactors(nutrients, targets);
  const label = isCurrentDay ? 'Score so far' : 'Final score';
  return {
    score: scored.score,
    label,
    nutrients,
    calorieFactor: scored.calorieFactor,
    proteinFactor: scored.proteinFactor,
    fibreFactor: scored.fibreFactor,
    fallbackCount,
    explanation: dailyScoreExplanation(nutrients, scored, label, entries.length, fallbackCount),
  };
}

function preferredBedtimeHour(profile: Profile) {
  const match = /^(\d+):(\d+)$/u.exec(profile.wakeTime ?? '');
  if (!match || profile.sleepHours == null) return 23;
  const bedtime =
    (Number(match[1]) * 60 + Number(match[2]) - Math.round(profile.sleepHours * 60) + 24 * 60) %
    (24 * 60);
  return Math.trunc(bedtime / 60);
}
function guidance(entries: Entry[], profile: Profile, now: number) {
  const last = entries.reduce<Entry | null>(
    (recent, entry) =>
      !recent || Date.parse(entry.timestamp) > Date.parse(recent.timestamp) ? entry : recent,
    null
  );
  const elapsed = last ? Math.max(0, now - Date.parse(last.timestamp)) : 0;
  const mealCopy = last
    ? `Your last recorded food was ${last.foodName} ${Math.floor(elapsed / 3600000)}h ${Math.floor((elapsed % 3600000) / 60000)}m ago.`
    : 'No food has been recorded today, so this estimate uses no meal timing input.';
  return [
    {
      id: 'training',
      title: 'Training window',
      timing: 'About 1–3 hours after a meal',
      explanation: `${mealCopy} This broad range is a practical estimate; comfort varies by meal size and person.`,
    },
    {
      id: 'sleep',
      title: 'Wind-down meal',
      timing: 'Finish a larger meal 2–3 hours before sleep',
      explanation: `Using your ${preferredBedtimeHour(profile)}:00 bedtime preference. This is a comfort estimate, not a medical rule.`,
    },
    {
      id: 'fast',
      title: 'Overnight pause',
      timing:
        profile.fastingThresholdHours == null
          ? 'Count from your last recorded food'
          : `Your reporting threshold is ${profile.fastingThresholdHours} hours`,
      explanation:
        'Calorie reports the recorded interval from your last food. The threshold is your display preference, not a prescription, and shorter intervals are not judged.',
    },
  ];
}

export function nativeDailySummary(
  entries: Entry[],
  foods: ReadonlyMap<string, ScoreFood>,
  profile: Profile,
  cycle: Cycle | null,
  date: string,
  timezone: string,
  now = Date.now()
) {
  const explanation = targetExplanation(profile);
  const targets = {
    calorieRange: cycle?.calorieRange ?? null,
    calorieTarget: explanation?.target.calories ?? null,
    proteinTarget: cycle?.proteinRange?.[0] ?? explanation?.target.protein ?? null,
    fibreTarget: explanation?.target.fibre ?? null,
  };
  return {
    targetExplanation: explanation,
    dailyScoreTargets: targets,
    dailyScore: dailyScore(entries, foods, targets, dateKey(now, timezone) === date),
    guidance: guidance(entries, profile, now),
  };
}
