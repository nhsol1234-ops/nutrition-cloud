"""하루 영양 목표 계산 (Mifflin-St Jeor 공식 기반 추정치)."""

ACTIVITY_FACTOR = {"sedentary": 1.2, "light": 1.375, "moderate": 1.55, "active": 1.725}
GOAL_CAL_ADJUST = {"diet": -500, "maintain": 0, "bulk": 300}
PROTEIN_G_PER_KG = {"diet": 1.6, "maintain": 1.2, "bulk": 1.8}
MIN_CALORIES = {"male": 1500, "female": 1200}
SODIUM_LIMIT_MG = 2000  # WHO 권고 상한


def calc_targets(sex: str, age: int, height_cm: float, weight_kg: float,
                 activity_level: str, goal: str) -> dict:
    bmr = 10 * weight_kg + 6.25 * height_cm - 5 * age + (5 if sex == "male" else -161)
    tdee = bmr * ACTIVITY_FACTOR[activity_level]
    calories = max(tdee + GOAL_CAL_ADJUST[goal], MIN_CALORIES[sex])

    protein_g = PROTEIN_G_PER_KG[goal] * weight_kg
    fat_g = calories * 0.25 / 9
    carbs_g = max((calories - protein_g * 4 - fat_g * 9) / 4, 0)
    sugar_g = calories * 0.10 / 4  # 당류는 총열량의 10% 이내

    return {
        "calories": round(calories),
        "carbs_g": round(carbs_g),
        "protein_g": round(protein_g),
        "fat_g": round(fat_g),
        "sugar_g": round(sugar_g),
        "sodium_mg": SODIUM_LIMIT_MG,
    }
