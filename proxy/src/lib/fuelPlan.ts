/// His race fuel plan. Tianjin (24 Oct): 5 gels and 4 tablets from 10 km.
/// Shenzhen (5 Dec): a hot, humid race run to finish, about 10 gels, a few
/// salt tablets and no bottle, so the gels sit on the 5 km stations from the
/// first one and the salt on every other water point. `km` is the kilometre
/// whose readout (or pack line) carries the cue: the one just before the station.
import { isHalf } from "./course";

export interface FuelStop {
    km: number;
    stationKm: number;
    item: "gel" | "salt";
    n: number;
    cue: string;
}

const FULL_FUEL: FuelStop[] = [
    { km: 5, stationKm: 5, item: "gel", n: 1, cue: "Gel one at this station, with water." },
    { km: 7, stationKm: 7.5, item: "salt", n: 1, cue: "Salt tablet one at the seven point five water." },
    { km: 10, stationKm: 10, item: "gel", n: 3, cue: "Gel three at this station, with water." },
    { km: 15, stationKm: 15, item: "gel", n: 3, cue: "Gel three at this station, with water." },
    { km: 17, stationKm: 17.5, item: "salt", n: 2, cue: "Salt tablet two at the seventeen point five water." },
    { km: 20, stationKm: 20, item: "gel", n: 4, cue: "Gel four at this station, with water." },
    { km: 25, stationKm: 25, item: "gel", n: 5, cue: "Gel five at this station, with water." },
    { km: 27, stationKm: 27.5, item: "salt", n: 3, cue: "Salt tablet three at the twenty seven point five water." },
    { km: 30, stationKm: 30, item: "gel", n: 6, cue: "Gel six at this station, with water." },
    { km: 35, stationKm: 35, item: "gel", n: 7, cue: "Gel seven at this station, with water." },
    { km: 37, stationKm: 37.5, item: "salt", n: 4, cue: "Salt tablet four at the thirty seven point five water." },
];

/// Nanning half (20 Dec): stations at 5, 7.5, 10, 12.5, 15, 17.5 and 20 km;
/// a gel on each of the first three drink stations; salt only if he cramps.
const HALF_FUEL: FuelStop[] = [
    { km: 5, stationKm: 5, item: "gel", n: 2, cue: "Gel two at this station, with water." },
    { km: 10, stationKm: 10, item: "gel", n: 3, cue: "Gel three at this station, with water." },
    { km: 15, stationKm: 15, item: "gel", n: 4, cue: "Gel four at this station, with water. It is the last one." },
];

export const RACE_FUEL: FuelStop[] = isHalf ? HALF_FUEL : FULL_FUEL;

const CUE_WORDS = /\b(gel|salt)\b/i;

export function fuelStopAt(km: number): FuelStop | undefined {
    return RACE_FUEL.find((s) => s.km === km);
}

/// The mechanical half: whatever the model wrote, the kilometre's cue is said.
export function withFuelCue(text: string, km: number): string {
    const stop = fuelStopAt(km);
    if (!stop || CUE_WORDS.test(text)) return text;
    return `${text.trim()} ${stop.cue}`;
}

export function fuelPlanBlock(): string[] {
    const stops = RACE_FUEL.map((s) => `- ${s.item === "gel" ? `gel ${s.n}` : `salt tablet ${s.n}`} at the ${s.stationKm} km station (cued in the km ${s.km} line)`);
    if (isHalf) {
        return [
            "FUEL PLAN (his own kit: 4 gels: gel one is taken about 15 minutes before his gun, gels two, three and four in the race, and a few salt tablets he does not plan to use; no bottle; every stop is at an aid station, always with water):",
            ...stops,
            "- water at EVERY station: 5, 7.5, 10, 12.5, 15, 17.5 and 20 km. Sports drink at 5, 10, 15 and 20; water at the point-fives, with food at 12.5 and 17.5.",
            "- no salt tablet is scheduled: never cue one unprompted. A calf or hamstring twinge means one salt tablet now, with water. A turning stomach means skip the next gel and keep the water.",
            "- no gel after 15 km: it lands after the finish.",
        ];
    }
    return [
        "FUEL PLAN (his own kit: about 10 gels, a few salt tablets, no bottle; every stop is at an aid station, always with water):",
        ...stops,
        "- water at EVERY station, one every 2.5 km: a cup to drink, a cup over the head and neck. Sponges at the point-five stations, mist from 17.5 km, sports drink at the 5 km stations.",
        "- spares: 3 gels. A calf or hamstring twinge means one extra salt tablet now, with water; at most one every 20 minutes. A turning stomach means skip the next gel and keep the water.",
        "- no gel in the last 5 km: it lands after the finish.",
    ];
}
