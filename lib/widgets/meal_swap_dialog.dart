import 'package:flutter/material.dart';

import '../models/meal_plan_preview.dart';

/// One place an ingredient can go on "Swap with another meal": [item] in
/// meal [slotIndex] trades places with it, or - when [item] is null, since
/// that meal has nothing in the same part of the meal - it simply moves
/// there.
class MealSwapTarget {
  const MealSwapTarget({required this.slotIndex, required this.mealLabel, this.item, this.hasRecipe = false});

  final int slotIndex;

  /// Names the meal, telling apart two meals of the same type and protein.
  final String mealLabel;
  final AnchorItem? item;

  /// Whether that meal's recipe is already generated - the swap discards it.
  final bool hasRecipe;

  bool isSameAs(MealSwapTarget other) => slotIndex == other.slotIndex && identical(item, other.item);
}

/// Asks which other meal [ingredient] should trade places with, among
/// [targets]. Resolves to the chosen target, or null when cancelled.
Future<MealSwapTarget?> showMealSwapDialog(
  BuildContext context, {
  required String ingredient,
  required String noun,
  required List<MealSwapTarget> targets,
}) {
  return showDialog<MealSwapTarget>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Swap $ingredient with another meal'),
      contentPadding: const EdgeInsets.fromLTRB(0, 16, 0, 0),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final target in targets)
              ListTile(
                key: ValueKey('swap-target-${target.slotIndex}-${target.item?.name ?? ''}'),
                leading: const Icon(Icons.swap_horiz),
                title: Text(target.mealLabel),
                subtitle: Text(
                  [
                    target.item == null ? 'No $noun - moves $ingredient there' : 'Trade for ${target.item!.name}',
                    if (target.hasRecipe) 'discards its recipe',
                  ].join(' - '),
                ),
                onTap: () => Navigator.pop(context, target),
              ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel'))],
    ),
  );
}
