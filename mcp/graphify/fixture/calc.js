import { add } from "./util.js"

export function total(items) {
  let sum = 0
  for (const item of items) sum = add(sum, item)
  return sum
}
