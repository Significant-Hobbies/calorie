import {
  HostedStore as SharedHostedStore,
  type JournalCipher,
  type MutationPlan as SharedMutationPlan,
} from 'significant-hobbies-hub/hosted-journal';
import type { NativeKind as RecordKind } from './contract';
import { calorieRecordPolicy } from './contract';

export { authorityResult, newRecord, type Owner } from 'significant-hobbies-hub/hosted-journal';
export type MutationPlan<T> = SharedMutationPlan<RecordKind, T>;

/** Calorie owns its own D1 binding and record contract. */
export class HostedStore extends SharedHostedStore<RecordKind> {
  constructor(db: D1Database, cipher: JournalCipher) {
    super(db, cipher, 'calorie', calorieRecordPolicy);
  }
}
