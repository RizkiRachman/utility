import { total } from "./calc.js"
import { greet } from "./util.js"

export function run(items) {
  return greet("world") + ": " + total(items)
}
