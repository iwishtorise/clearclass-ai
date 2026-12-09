interface MeterProps {
  level: number;
  label: string;
  tone: "input" | "output";
}

const SEGMENTS = 22;

export function Meter({ level, label, tone }: MeterProps) {
  const lit = Math.round(level * SEGMENTS);
  const percent = Math.round(level * 100);

  return (
    <div className={`meter meter--${tone}`}>
      <div className="meter__head">
        <span>{label}</span>
        <span className="meter__value">{percent}%</span>
      </div>
      <div
        className="meter__bars"
        role="meter"
        aria-label={label}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={percent}
      >
        {Array.from({ length: SEGMENTS }, (_, index) => (
          <span key={index} className={index < lit ? "is-on" : ""} />
        ))}
      </div>
    </div>
  );
}
