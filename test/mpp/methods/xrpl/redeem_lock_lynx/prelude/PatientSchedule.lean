module

public import Lynx

@[expose] public section

/-! A schedule for `reaches:` laws of `MPP.Methods.XRPL.RedeemLockLynxTest`.

Lynx timers are untimed, so a receive with a timeout may expire at any step.
`lynx_check` searches runs depth first, taking a receive's timeout before the
signal that would wake it, and exhausts its budget on runs where the waiter
gives up. `patient` instead names the run in which no receive times out while
another step exists. It is only a candidate: `Lynx.reachable_of_schedule`
has the kernel follow it (`Config.reaches`), so nothing here is trusted. -/

namespace PatientSchedule

open Lynx Lynx.Concurrent.Kernel

/-- Whether a step is a receive timing out. -/
def expires : Lynx.Concurrent.Event → Bool
  | .timeout _ => true
  | _ => false

/-- The position of the first step that is not a receive timing out, or the
position after the last step when every step is one. -/
def patientIndex : Nat → List (Lynx.Concurrent.Event × Config α) → Nat
  | index, [] => index
  | index, (event, _) :: rest => if expires event then patientIndex (index + 1) rest else index

/-- The schedule that takes, at most `fuel` times, the first step that is not
a receive timing out, and the first step when every step is one. -/
def patient : Nat → Config α → List Nat
  | 0, _ => []
  | fuel + 1, config =>
    match config.successors with
    | [] => []
    | successors =>
      let index := patientIndex 0 successors
      let index := if index < successors.length then index else 0
      match successors[index]? with
      | some (_, next) => index :: patient fuel next
      | none => []

end PatientSchedule
