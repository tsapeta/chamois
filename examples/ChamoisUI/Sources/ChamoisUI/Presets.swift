import Foundation

struct ChamoisUIPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let icon: String
    let subtitle: String
    let code: String
}

enum ChamoisUIPresets {
    static let all: [ChamoisUIPreset] = [counter, todo, settingsSheet, bench200]

    static let counter = ChamoisUIPreset(
        id: "counter",
        name: "Counter & Spring",
        icon: "sparkles",
        subtitle: "TSX components, useState, withAnimation('spring'), and SF Symbols",
        code: #"""
// 100% native SwiftUI rendered from TSX via Chamois zero-copy seam.
// Edit JSX below and press Cmd+R to hot-reload live!

function StatBadge(props: { label: string; value: string; color: string }) {
  return (
    <VStack alignment="leading" spacing={3} padding={12} fillWidth
            background="card" cornerRadius={10} borderWidth={1} borderColor="border">
      <Text font="caption" color="muted">{props.label}</Text>
      <Text font="title3" bold monospaced color={props.color}>{props.value}</Text>
    </VStack>
  );
}

function App() {
  const [count, setCount] = useState(4);
  const [accent, setAccent] = useState("amber");
  const [pulsed, setPulsed] = useState(false);

  const bump = (delta: number) => {
    withAnimation("spring", () => {
      setCount((c: number) => Math.max(0, Math.min(10, c + delta)));
      setPulsed((p: boolean) => !p);
    });
  };

  return (
    <VStack alignment="leading" spacing={16} padding={20} fillWidth>
      <HStack spacing={12} fillWidth>
        <ZStack width={48} height={48} background={accent + "/0.18"}
                cornerRadius={12} borderWidth={1} borderColor={accent + "/0.55"}
                scale={pulsed ? 1.08 : 1.0} rotation={pulsed ? 8 : 0}>
          <Image systemName="bolt.fill" fontSize={22} color={accent} />
        </ZStack>
        <VStack alignment="leading" spacing={2}>
          <Text font="title2" bold>ChamoisUI Counter</Text>
          <Text font="caption" color="muted">
            React-style TSX driving @Observable SwiftUI views directly
          </Text>
        </VStack>
        <Spacer />
        <Text font="largeTitle" bold monospaced color={accent}>{count}</Text>
      </HStack>

      <HStack spacing={10} fillWidth>
        <StatBadge label="Progress" value={Math.round(count * 10) + "%"} color={accent} />
        <StatBadge label="Parity" value={count % 2 === 0 ? "Even" : "Odd"} color="sky" />
        <StatBadge label="Bridge" value="Zero JSON" color="emerald" />
      </HStack>

      <VStack alignment="leading" spacing={8} padding={14} fillWidth
              background="card" cornerRadius={12} borderWidth={1} borderColor="border">
        <HStack fillWidth>
          <Text font="subheadline" weight="semibold">Energy Level</Text>
          <Spacer />
          <Text font="caption" monospaced color="muted">{count} / 10</Text>
        </HStack>
        <ProgressView value={count} max={10} tint={accent} />
        <HStack spacing={8}>
          <Button buttonStyle="bordered" onTap={() => bump(-1)} disabled={count <= 0}>
            -1
          </Button>
          <Button buttonStyle="borderedProminent" tint={accent}
                  onTap={() => bump(1)} disabled={count >= 10}>
            +1 Spring
          </Button>
          <Spacer />
          <Button buttonStyle="bordered" onTap={() => withAnimation("smooth", () => setCount(0))}>
            Reset
          </Button>
        </HStack>
      </VStack>

      <VStack alignment="leading" spacing={8} padding={14} fillWidth
              background="card" cornerRadius={12} borderWidth={1} borderColor="border">
        <Text font="caption" color="muted">Accent Theme (live SwiftUI tint)</Text>
        <HStack spacing={8}>
          {["amber", "emerald", "sky", "violet", "pink"].map((c: string) => (
            <Button key={c} buttonStyle={accent === c ? "borderedProminent" : "bordered"}
                    tint={c} controlSize="small"
                    onTap={() => withAnimation("snappy", () => setAccent(c))}>
              {c}
            </Button>
          ))}
        </HStack>
      </VStack>
    </VStack>
  );
}
"""#
    )

    static let todo = ChamoisUIPreset(
        id: "todo",
        name: "Todo App",
        icon: "checklist",
        subtitle: "Controlled TextField, keyed List reconciliation, Toggle rows, and filters",
        code: #"""
// Controlled SwiftUI Todo App with keyed list diffing & useMemo.
// TextField edits fire synchronously on @MainActor (zero lag).

interface TodoItem {
  id: number;
  title: string;
  done: boolean;
}

function App() {
  const [draft, setDraft] = useState("");
  const [filter, setFilter] = useState("All");
  const [nextId, setNextId] = useState(4);
  const [items, setItems] = useState([
    { id: 1, title: "Ship Chamois 99.4% Test262", done: true },
    { id: 2, title: "Zero-copy SwiftUINode seam", done: true },
    { id: 3, title: "Record ChamoisUI launch demo", done: false }
  ]);

  const addItem = () => {
    const trimmed = draft.trim();
    if (!trimmed) return;
    withAnimation("snappy", () => {
      setItems((prev: TodoItem[]) => [{ id: nextId, title: trimmed, done: false }].concat(prev));
      setNextId((n: number) => n + 1);
      setDraft("");
    });
  };

  const toggleItem = (id: number) => {
    withAnimation("snappy", () => {
      setItems((prev: TodoItem[]) =>
        prev.map((it: TodoItem) => it.id === id ? { id: it.id, title: it.title, done: !it.done } : it)
      );
    });
  };

  const removeItem = (id: number) => {
    withAnimation("smooth", () => {
      setItems((prev: TodoItem[]) => prev.filter((it: TodoItem) => it.id !== id));
    });
  };

  const doneCount = useMemo(
    () => items.filter((it: TodoItem) => it.done).length,
    [items]
  );

  const visible = useMemo(() => {
    if (filter === "Active") return items.filter((it: TodoItem) => !it.done);
    if (filter === "Done") return items.filter((it: TodoItem) => it.done);
    return items;
  }, [items, filter]);

  return (
    <VStack alignment="leading" spacing={14} padding={20} fillWidth fillHeight>
      <HStack fillWidth>
        <VStack alignment="leading" spacing={2}>
          <Text font="title2" bold>Chamois Tasks</Text>
          <Text font="caption" color="muted">
            {doneCount} of {items.length} completed
          </Text>
        </VStack>
        <Spacer />
        <Picker options={["All", "Active", "Done"]}
                selection={filter} onChange={setFilter} width={210} />
      </HStack>

      <ProgressView value={doneCount} max={Math.max(1, items.length)} tint="emerald" />

      <HStack spacing={8} fillWidth>
        <TextField placeholder="Add a native SwiftUI task..."
                   text={draft} onChange={setDraft} onSubmit={addItem} />
        <Button buttonStyle="borderedProminent" tint="amber" onTap={addItem}>
          Add
        </Button>
      </HStack>

      <List spacing={8} fillWidth fillHeight>
        {visible.map((it: TodoItem) => (
          <HStack key={it.id} spacing={10} paddingH={12} paddingV={10} fillWidth
                  background="card" cornerRadius={10} borderWidth={1} borderColor="border">
            <Toggle isOn={it.done} tint="emerald" onChange={() => toggleItem(it.id)} />
            <Text color={it.done ? "muted" : "primary"}
                  weight={it.done ? "regular" : "medium"}>
              {it.title}
            </Text>
            <Spacer />
            <Button buttonStyle="plain" color="muted" onTap={() => removeItem(it.id)}>
              <Image systemName="trash" fontSize={12} color="crimson" />
            </Button>
          </HStack>
        ))}
      </List>
    </VStack>
  );
}
"""#
    )

    static let settingsSheet = ChamoisUIPreset(
        id: "sheet",
        name: "Form & Sheet",
        icon: "slider.horizontal.3",
        subtitle: "Live SwiftUI controls (Slider, Toggle, Picker) + native .sheet modal",
        code: #"""
// Native SwiftUI Form controls + real .sheet(isPresented:) modal.
// Every Slider drag mutates SwiftUINode directly via C-ABI fastProperty.

function App() {
  const [name, setName] = useState("Alpine Pass");
  const [radius, setRadius] = useState(18);
  const [elevation, setElevation] = useState(12);
  const [glow, setGlow] = useState(true);
  const [badgeColor, setBadgeColor] = useState("amber");
  const [sheetOpen, setSheetOpen] = useState(false);

  return (
    <VStack alignment="leading" spacing={16} padding={20} fillWidth>
      <Text font="title2" bold>Live Card Designer</Text>

      <HStack spacing={14} padding={18} fillWidth
              background={glow ? badgeColor + "/0.16" : "card"}
              cornerRadius={radius} borderWidth={1.5}
              borderColor={glow ? badgeColor + "/0.7" : "border"}
              shadowRadius={elevation}>
        <ZStack width={52} height={52} background={badgeColor}
                cornerRadius={Math.max(6, radius - 4)}>
          <Image systemName="mountain.2.fill" fontSize={22} color="black" />
        </ZStack>
        <VStack alignment="leading" spacing={4}>
          <Text font="headline" bold>{name || "Untitled Card"}</Text>
          <Text font="caption" color="muted">
            Radius {Math.round(radius)}pt · Shadow {Math.round(elevation)}pt · Live TSX
          </Text>
        </VStack>
        <Spacer />
        <Button buttonStyle="borderedProminent" tint={badgeColor}
                onTap={() => setSheetOpen(true)}>
          Inspect
        </Button>
      </HStack>

      <VStack alignment="leading" spacing={12} padding={16} fillWidth
              background="card" cornerRadius={12} borderWidth={1} borderColor="border">
        <HStack spacing={10} fillWidth>
          <Text font="subheadline" alignment="leading" width={84}>Card Title</Text>
          <TextField placeholder="Card title..." text={name} onChange={setName} />
        </HStack>

        <HStack spacing={10} fillWidth>
          <Text font="subheadline" alignment="leading" width={84}>Corner</Text>
          <Slider value={radius} min={0} max={28} tint={badgeColor} onChange={setRadius} />
          <Text font="caption" monospaced color={badgeColor} alignment="trailing" width={32}>
            {Math.round(radius)}
          </Text>
        </HStack>

        <HStack spacing={10} fillWidth>
          <Text font="subheadline" alignment="leading" width={84}>Shadow</Text>
          <Slider value={elevation} min={0} max={24} tint={badgeColor} onChange={setElevation} />
          <Text font="caption" monospaced color={badgeColor} alignment="trailing" width={32}>
            {Math.round(elevation)}
          </Text>
        </HStack>

        <Toggle isOn={glow} tint={badgeColor}
                onChange={(v: boolean) => withAnimation("smooth", () => setGlow(v))}>
          Ambient tint glow
        </Toggle>

        <Picker title="Accent" options={["amber", "emerald", "sky", "violet"]}
                selection={badgeColor}
                onChange={(c: string) => withAnimation("snappy", () => setBadgeColor(c))} />
      </VStack>

      <Sheet isPresented={sheetOpen} onDismiss={() => setSheetOpen(false)}>
        <HStack spacing={10}>
          <Image systemName="checkmark.seal.fill" fontSize={22} color="emerald" />
          <Text font="title3" bold>Native macOS SwiftUI Sheet</Text>
        </HStack>
        <Text color="muted">
          Presented directly by SwiftUI .sheet(isPresented:) and controlled by
          React useState(false) running in Chamois.
        </Text>
        <VStack alignment="leading" spacing={6} padding={12} fillWidth
                background="card" cornerRadius={10} borderWidth={1} borderColor="border">
          <Text font="caption" monospaced>Title: {name}</Text>
          <Text font="caption" monospaced>Corner Radius: {Math.round(radius)} pt</Text>
          <Text font="caption" monospaced>Accent: {badgeColor}</Text>
        </VStack>
        <HStack fillWidth>
          <Spacer />
          <Button buttonStyle="borderedProminent" tint={badgeColor}
                  onTap={() => setSheetOpen(false)}>
            Done
          </Button>
        </HStack>
      </Sheet>
    </VStack>
  );
}
"""#
    )

    static let bench200 = ChamoisUIPreset(
        id: "bench200",
        name: "200-Node Bench",
        icon: "gauge.with.needle.fill",
        subtitle: "200 keyed SwiftUI rows: click +1 to mutate 1 leaf @Observable node in microseconds",
        code: #"""
// Stress test: 200 live keyed SwiftUI rows driven by TSX.
// Clicking "+1 Row #0" mutates ONLY 1 Swift @Observable leaf!

interface Row {
  id: number;
  label: string;
  hits: number;
}

function makeRows(): Row[] {
  const arr: Row[] = [];
  for (let i = 0; i < 200; i++) {
    arr.push({ id: i, label: "Worker Node #" + i, hits: (i * 7) % 100 });
  }
  return arr;
}

const RowView = memo(function RowView(props: { row: Row; onBump: (id: number) => void }) {
  const r = props.row;
  return (
    <HStack spacing={10} paddingH={10} paddingV={6} fillWidth
            background="card" cornerRadius={8} borderWidth={1} borderColor="border">
      <Text font="caption" monospaced color="muted" width={36}>#{r.id}</Text>
      <Text font="subheadline">{r.label}</Text>
      <Spacer />
      <Text font="caption" bold monospaced color="emerald">{r.hits} ops</Text>
      <Button buttonStyle="bordered" controlSize="mini" onTap={() => props.onBump(r.id)}>
        +1
      </Button>
    </HStack>
  );
});

function App() {
  const [rows, setRows] = useState(makeRows);

  const bumpFirst = useCallback(() => {
    setRows((prev: Row[]) => {
      const next = prev.slice();
      const r = next[0];
      next[0] = { id: r.id, label: r.label, hits: r.hits + 1 };
      return next;
    });
  }, []);

  const bumpOne = useCallback((id: number) => {
    setRows((prev: Row[]) =>
      prev.map((r: Row) => r.id === id ? { id: r.id, label: r.label, hits: r.hits + 1 } : r)
    );
  }, []);

  const reverseRows = useCallback(() => {
    withAnimation("snappy", () => {
      setRows((prev: Row[]) => prev.slice().reverse());
    });
  }, []);

  return (
    <VStack alignment="leading" spacing={12} padding={18} fillWidth fillHeight>
      <HStack spacing={8} fillWidth>
        <VStack alignment="leading" spacing={2}>
          <Text font="title3" bold>200 Live Keyed SwiftUI Rows</Text>
          <Text font="caption" color="muted">
            memo(RowView) + @Observable: only 1 leaf updates on +1!
          </Text>
        </VStack>
        <Spacer />
        <Button buttonStyle="borderedProminent" tint="amber" onTap={bumpFirst}>
          +1 Row #0
        </Button>
        <Button buttonStyle="bordered" onTap={reverseRows}>
          Reverse
        </Button>
      </HStack>

      <List spacing={5} fillWidth fillHeight>
        {rows.map((r: Row) => (
          <RowView key={r.id} row={r} onBump={bumpOne} />
        ))}
      </List>
    </VStack>
  );
}
"""#
    )
}
