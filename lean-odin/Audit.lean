import Lean
open Lean

abbrev AuditM := StateM Environment
instance : MonadEnv AuditM where
  getEnv := get
  modifyEnv f := modify f

def esc (s : String) : String :=
  s.foldl (fun acc c =>
    if c == '"' then acc ++ "\\\"" else if c == '\\' then acc ++ "\\\\"
    else if c == '\n' then acc ++ "\\n" else if c == '\t' then acc ++ "\\t" else acc.push c) ""

def jarr (xs : Array String) : String :=
  "[" ++ String.intercalate "," (xs.toList.map fun s => "\"" ++ esc s ++ "\"") ++ "]"

def typeName (e : Expr) : String :=
  match e with
  | .const n _ => s!"{n}"
  | other => s!"?{other}"

def exportShape : Expr → Array String → Array String × String
  | .forallE _ d b _, acc => exportShape b (acc.push (typeName d))
  | .const n _, acc => (acc, s!"{n}")
  | other, acc => (acc, s!"?{other}")

unsafe def main (args : List String) : IO UInt32 := do
  let [mode, olean, modName, result] := args | throw (IO.userError "usage: audit MODE OLEAN MODULE RESULT")
  let (md, _) ← readModuleData olean
  let modN := modName.toName
  let env ← importModules #[{ module := modN }] {} 0
  let mut problems : Array String := #[]
  -- kernel replay of the module's own declarations on top of its imports
  let base ← importModules md.imports {} 0
  let mut table : Std.HashMap Name ConstantInfo := {}
  for i in [0:md.constNames.size] do
    table := table.insert md.constNames[i]! md.constants[i]!
  try
    let _ ← Kernel.Environment.replay table base.toKernelEnv
  catch e =>
    problems := problems.push s!"kernel rejected the module: {e.toString}"
  let allowed : List Name := [``propext, ``Classical.choice, ``Quot.sound]
  let csimp := (Compiler.CSimp.ext.getState env).map.toList.map (·.2)
  let mut declarations := 0
  let mut theorems := 0
  let mut exportRows : Array (String × String × Array String × String) := #[]
  let mut st := env
  -- Audit every project dependency, including precompiled modules on LEAN_PATH.
  -- Trust the installed toolchain by canonical file location, never by module name.
  let lib ← IO.FS.realPath (← getLibDir (← findSysroot))
  for imported in env.header.moduleNames do
    let own := imported == modN
    let file ← IO.FS.realPath (← findOLean imported)
    if !own && lib.components.isPrefixOf file.components then continue
    let md ← if own then pure md else do
      let (dep, _) ← readModuleData file
      pure dep
    for i in [0:md.constNames.size] do
      let name := md.constNames[i]!
      let info := md.constants[i]!
      if own then
        declarations := declarations + 1
        if info matches .thmInfo _ then theorems := theorems + 1
      -- Lean generates an unsafe classifier for each inductive. Require the
      -- actual constructor-index replacement and its parent type, not just a suffix.
      let classifier := match name with
        | .str (.str parent "ctorIdx") "_impl" =>
          (Compiler.getImplementedBy? env (.str parent "ctorIdx") == some name) &&
            (match env.find? parent with | some (.inductInfo _) => true | _ => false) &&
            (getExportNameFor? env name).isNone
        | _ => false
      if info.isUnsafe && !classifier then
        problems := problems.push s!"{name} is unsafe"
      if info matches .axiomInfo _ then
        problems := problems.push s!"{name} is a custom axiom"
      let (axioms, st') := (collectAxioms name : AuditM (Array Name)).run st
      st := st'
      for ax in axioms do
        if !allowed.contains ax then
          problems := problems.push s!"{name} depends on {ax}"
      match Compiler.getImplementedBy? env name with
      | some target =>
        -- Lean itself marks the constructor index of an enumeration-like inductive type
        -- (`T.ctorIdx`, implemented by `T.ctorIdx._impl`); nothing else is let through
        let generated := match name with
          | .str p "ctorIdx" =>
            target == .str name "_impl" && (match env.find? p with | some (.inductInfo _) => true | _ => false)
          | _ => false
        if !(info matches .opaqueInfo _) && !generated then
          problems := problems.push s!"{name} is marked @[implemented_by {target}]: the code that runs is not the definition that is proved"
      | none => pure ()
      if isExtern env name then
        problems := problems.push s!"{name} is marked @[extern]: the code that runs is not the definition that is proved"
      for ent in csimp do
        if ent.thmName == name || ent.fromDeclName == name || ent.toDeclName == name then
          problems := problems.push s!"{name} takes part in @[csimp] {ent.thmName}: the code that runs is not the definition that is proved"
      if !own then continue
      if let some ex := getExportNameFor? env name then
        if info matches .opaqueInfo _ then
          problems := problems.push s!"{name} is an opaque export"
        let (params, res) := exportShape info.type #[]
        exportRows := exportRows.push (s!"{ex}", s!"{name}", params, res)
  let problems2 := (problems.qsort (· < ·)).foldl (fun acc p => if acc.contains p then acc else acc.push p) #[]
  let rows := exportRows.qsort (fun a b => a.1 < b.1)
  let rowJson := rows.map fun (e, n, ps, r) =>
    "{\"export\":\"" ++ esc e ++ "\",\"lean\":\"" ++ esc n ++ "\",\"params\":" ++ jarr ps ++ ",\"result\":\"" ++ esc r ++ "\"}"
  IO.FS.writeFile result
    ("{\"mode\":\"" ++ mode ++ "\",\"declarations\":" ++ toString declarations ++ ",\"theorems\":" ++ toString theorems ++
      ",\"problems\":" ++ jarr problems2 ++ ",\"exports\":[" ++ String.intercalate "," rowJson.toList ++ "]}")
  return 0
