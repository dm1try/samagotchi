// JSON.parse for an answer that may hold a whole number past 2^53 (an id a
// page's script put in a table): such a number is a BigInt, with every digit,
// where JSON.parse rounds it. Everything else is as JSON.parse reads it, a
// float of any size too. A browser that doesn't give a reviver the number's
// source (Safari before 18.4) rounds, as JSON.parse does. JSON.stringify
// refuses a BigInt: for an answer that is only shown.
const WHOLE = /^-?\d+$/;

export function exactJson(text) {
  return JSON.parse(text, (_key, value, context) => {
    if (typeof value !== "number" || Number.isSafeInteger(value)) return value;
    const source = context?.source;
    return source && WHOLE.test(source) ? BigInt(source) : value;
  });
}
