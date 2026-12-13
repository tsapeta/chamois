export interface Vec2 {
    x: number;
    y: number;
}

export function scale(v: Vec2, factor: number): Vec2 {
    return { x: v.x * factor, y: v.y * factor };
}

export function length(v: Vec2): number {
    return Math.sqrt(v.x * v.x + v.y * v.y);
}
