import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:laplanif/models/deal_item.dart';
import 'package:laplanif/models/flyer_page.dart';
import 'package:laplanif/models/meal_history.dart';
import 'package:laplanif/models/meal_plan_config.dart';
import 'package:laplanif/models/meal_plan_full.dart';
import 'package:laplanif/models/meal_plan_preview.dart';
import 'package:laplanif/models/store_config.dart';
import 'package:laplanif/screens/planif_deals_screen.dart';
import 'package:laplanif/screens/planif_screen.dart';
import 'package:laplanif/services/ai_config_repository.dart';
import 'package:laplanif/services/ai_deal_extraction_service.dart';
import 'package:laplanif/services/deal_cache_repository.dart';
import 'package:laplanif/services/deal_preference_repository.dart';
import 'package:laplanif/services/flyer_scraper_service.dart';
import 'package:laplanif/services/meal_history_repository.dart';
import 'package:laplanif/services/meal_plan_config_repository.dart';
import 'package:laplanif/services/meal_plan_draft_repository.dart';
import 'package:laplanif/services/meal_plan_generation_service.dart';
import 'package:laplanif/services/meal_plan_preview_service.dart';
import 'package:laplanif/services/model_fallback_controller.dart';
import 'package:laplanif/services/store_config_repository.dart';
import 'package:laplanif/widgets/suggestion_request_dialog.dart';

class _FakePagesScraper extends FlyerScraperService {
  _FakePagesScraper(this._pages);

  final Map<String, List<FlyerPage>> _pages;

  @override
  Future<List<FlyerPage>> fetchPages(StoreConfig store) async {
    final pages = _pages[store.id];
    if (pages == null) throw Exception('no pages for ${store.id}');
    return pages;
  }
}

class _FakeExtractionService extends AiDealExtractionService {
  _FakeExtractionService(this._handlers);

  final Map<String, Future<List<DealItem>> Function()> _handlers;

  @override
  Future<List<DealItem>> extractItems({
    required String apiKey,
    required String storeName,
    required List<FlyerPage> pages,
    String? model,
  }) {
    final handler = _handlers[storeName];
    if (handler == null) throw Exception('no handler for $storeName');
    return handler();
  }
}

/// Extraction fake for exercising the model-fallback/rate-limit flow: the
/// caller decides what happens per model, independent of which store asked.
class _FakeModelAwareExtractionService extends AiDealExtractionService {
  _FakeModelAwareExtractionService(this._byModel);

  final Future<List<DealItem>> Function(String model, String storeName) _byModel;

  @override
  Future<List<DealItem>> extractItems({
    required String apiKey,
    required String storeName,
    required List<FlyerPage> pages,
    String? model,
  }) {
    return _byModel(model!, storeName);
  }
}

/// Extraction fake for exercising _fetchStore's own chunking: the caller
/// decides what happens per call, given which chunk of pages it was sent.
class _FakeChunkAwareExtractionService extends AiDealExtractionService {
  _FakeChunkAwareExtractionService(this._handler);

  final Future<List<DealItem>> Function(List<FlyerPage> pages, int callNumber) _handler;
  int _callCount = 0;

  @override
  Future<List<DealItem>> extractItems({
    required String apiKey,
    required String storeName,
    required List<FlyerPage> pages,
    String? model,
  }) {
    _callCount++;
    return _handler(pages, _callCount);
  }
}

/// Like _FakeChunkAwareExtractionService, but keyed per store so one store's
/// chunked behavior can be exercised while another store is held open.
class _FakeMultiStoreChunkAwareExtractionService extends AiDealExtractionService {
  _FakeMultiStoreChunkAwareExtractionService(this._handlers);

  final Map<String, Future<List<DealItem>> Function(List<FlyerPage> pages, int callNumber)> _handlers;
  final Map<String, int> _callCounts = {};

  @override
  Future<List<DealItem>> extractItems({
    required String apiKey,
    required String storeName,
    required List<FlyerPage> pages,
    String? model,
  }) {
    final handler = _handlers[storeName];
    if (handler == null) throw Exception('no handler for $storeName');
    final callNumber = (_callCounts[storeName] ?? 0) + 1;
    _callCounts[storeName] = callNumber;
    return handler(pages, callNumber);
  }
}

/// Preview-service fake: the caller decides what preview comes back for a
/// given set of slots/portions/items, independent of the real AI call.
class _FakePreviewService extends MealPlanPreviewService {
  _FakePreviewService(this._handler, {this.replacementHandler});

  /// Answers suggestReplacement - given the ingredient being replaced and
  /// its role. Unset, the call fails.
  final Future<AnchorItem> Function(AnchorItem? replacing, AnchorRole role, List<AnchorItem> alreadyUsed)?
  replacementHandler;

  /// Every ingredient suggestReplacement was asked to replace (null when
  /// filling an empty row), in order.
  final List<AnchorItem?> replacementCalls = [];

  /// The user's request passed with every previewMealPlan / suggestReplacement call, in order.
  final List<String> previewRequests = [];
  final List<String> replacementRequests = [];

  @override
  Future<AnchorItem> suggestReplacement({
    required String apiKey,
    required MealSlotPreview slot,
    AnchorItem? replacing,
    required AnchorRole role,
    required List<DealItem> items,
    List<AnchorItem> alreadyUsedAnchors = const [],
    String dietaryNotes = '',
    String request = '',
    String? model,
  }) {
    replacementCalls.add(replacing);
    replacementRequests.add(request);
    final handler = replacementHandler;
    if (handler == null) throw Exception('no replacement handler');
    return handler(replacing, role, alreadyUsedAnchors);
  }

  final Future<MealPlanPreview> Function(List<MealSlot> mealSlots, int portionsPerMeal, List<DealItem> items) _handler;

  /// Every mealSlots list passed to previewMealPlan, in call order - lets
  /// tests assert a regenerate call only asked for the one slot it targets.
  final List<List<MealSlot>> calls = [];

  /// Every alreadyUsedAnchors list passed to previewMealPlan, in call order -
  /// lets tests assert a regenerate call told the AI which anchors the other
  /// slots already claimed.
  final List<List<AnchorItem>> usedAnchorsCalls = [];

  /// Every otherSlots list passed to previewMealPlan, in call order - lets
  /// tests assert a regenerate call told the AI the other slots' counts.
  final List<List<MealSlotPreview>> otherSlotsCalls = [];

  /// Every portionsPerMeal/dietaryNotes passed to previewMealPlan, in call
  /// order - lets tests assert the structure step's edits actually reached
  /// the generation call, not just the meal slots.
  final List<int> portionsPerMealCalls = [];
  final List<String> dietaryNotesCalls = [];

  @override
  Future<MealPlanPreview> previewMealPlan({
    required String apiKey,
    required List<MealSlot> mealSlots,
    required int portionsPerMeal,
    required List<DealItem> items,
    List<AnchorItem> alreadyUsedAnchors = const [],
    List<MealSlotPreview> otherSlots = const [],
    List<RecentHistoryItem> recentlyUsed = const [],
    String dietaryNotes = '',
    String request = '',
    String? model,
  }) {
    calls.add(mealSlots);
    otherSlotsCalls.add(otherSlots);
    usedAnchorsCalls.add(alreadyUsedAnchors);
    portionsPerMealCalls.add(portionsPerMeal);
    dietaryNotesCalls.add(dietaryNotes);
    previewRequests.add(request);
    return _handler(mealSlots, portionsPerMeal, items);
  }
}

/// Preview-service fake whose calls never resolve on their own - each call
/// gets its own Completer, exposed in call order, so a test can hold a
/// specific call pending (e.g. to inspect a loading spinner) before
/// completing it explicitly.
class _FakeDeferredPreviewService extends MealPlanPreviewService {
  final List<Completer<MealPlanPreview>> completers = [];

  @override
  Future<MealPlanPreview> previewMealPlan({
    required String apiKey,
    required List<MealSlot> mealSlots,
    required int portionsPerMeal,
    required List<DealItem> items,
    List<AnchorItem> alreadyUsedAnchors = const [],
    List<MealSlotPreview> otherSlots = const [],
    List<RecentHistoryItem> recentlyUsed = const [],
    String dietaryNotes = '',
    String request = '',
    String? model,
  }) {
    final completer = Completer<MealPlanPreview>();
    completers.add(completer);
    return completer.future;
  }
}

/// Preview-service fake for exercising the model-fallback/rate-limit flow on
/// the preview call: the caller decides what happens per model.
class _FakeModelAwarePreviewService extends MealPlanPreviewService {
  _FakeModelAwarePreviewService(this._byModel);

  final Future<MealPlanPreview> Function(String model) _byModel;

  @override
  Future<MealPlanPreview> previewMealPlan({
    required String apiKey,
    required List<MealSlot> mealSlots,
    required int portionsPerMeal,
    required List<DealItem> items,
    List<AnchorItem> alreadyUsedAnchors = const [],
    List<MealSlotPreview> otherSlots = const [],
    List<RecentHistoryItem> recentlyUsed = const [],
    String dietaryNotes = '',
    String request = '',
    String? model,
  }) {
    return _byModel(model!);
  }

  /// Rate-limited on model-a like the other calls here, then swaps in Ground pork.
  @override
  Future<AnchorItem> suggestReplacement({
    required String apiKey,
    required MealSlotPreview slot,
    AnchorItem? replacing,
    required AnchorRole role,
    required List<DealItem> items,
    List<AnchorItem> alreadyUsedAnchors = const [],
    String dietaryNotes = '',
    String request = '',
    String? model,
  }) async {
    if (model == 'model-a') throw RateLimitedException(model!);
    return AnchorItem(name: 'Ground pork', store: 'IGA', role: role);
  }
}

/// Generation-service fake: the caller decides what full plan comes back for
/// a given set of confirmed preview slots/items, independent of the real AI
/// call.
class _FakeGenerationService extends MealPlanGenerationService {
  _FakeGenerationService(this._handler);

  final Future<MealPlanFull> Function(List<MealSlotPreview> slots, List<DealItem> items) _handler;

  /// Every otherMeals list passed to generateMealPlan, in call order - lets
  /// tests assert the other slots' current state (and, once generated,
  /// their own recipes) actually reached the generation call.
  final List<List<OtherWeekMeal>> otherMealsCalls = [];

  /// The user's request sent with every generateMealPlan call, in order.
  final List<String> requests = [];

  @override
  Future<MealPlanFull> generateMealPlan({
    required String apiKey,
    required List<MealSlotPreview> slots,
    required List<DealItem> items,
    String dietaryNotes = '',
    String request = '',
    String? model,
    List<String>? groundingModels,
    List<OtherWeekMeal> otherMeals = const [],
    void Function(String phase)? onPhase,
  }) {
    otherMealsCalls.add(otherMeals);
    requests.add(request);
    return _handler(slots, items);
  }
}

/// Generation-service fake for exercising the model-fallback/rate-limit flow
/// on the full-plan generation call: the caller decides what happens per
/// model.
class _FakeModelAwareGenerationService extends MealPlanGenerationService {
  _FakeModelAwareGenerationService(this._byModel);

  final Future<MealPlanFull> Function(String model) _byModel;

  @override
  Future<MealPlanFull> generateMealPlan({
    required String apiKey,
    required List<MealSlotPreview> slots,
    required List<DealItem> items,
    String dietaryNotes = '',
    String request = '',
    String? model,
    List<String>? groundingModels,
    List<OtherWeekMeal> otherMeals = const [],
    void Function(String phase)? onPhase,
  }) {
    return _byModel(model!);
  }
}

/// Generation-service fake whose calls never resolve on their own - each
/// call gets its own Completer, exposed in call order, so a test can hold a
/// specific call pending (e.g. to inspect the review card's own loading
/// spinner, shown while a first-time generation hasn't produced a recipe
/// yet) before completing it explicitly.
class _FakeDeferredGenerationService extends MealPlanGenerationService {
  final List<Completer<MealPlanFull>> completers = [];

  /// Each call's onPhase callback, in call order, so a test can move a
  /// pending call from 'research' to 'extraction' at will (see
  /// generateMealPlan below, which always reports 'research' up front, same
  /// as the real service).
  final List<void Function(String phase)?> onPhaseCallbacks = [];

  @override
  Future<MealPlanFull> generateMealPlan({
    required String apiKey,
    required List<MealSlotPreview> slots,
    required List<DealItem> items,
    String dietaryNotes = '',
    String request = '',
    String? model,
    List<String>? groundingModels,
    List<OtherWeekMeal> otherMeals = const [],
    void Function(String phase)? onPhase,
  }) {
    // Mirrors the real service, which reports the research phase before its
    // (here, indefinitely pending) network call - so a test holding this
    // call open still sees the card's phase-specific loading text rather
    // than a bare "Generating…" that would collide with the review bar's
    // own button label.
    onPhase?.call('research');
    onPhaseCallbacks.add(onPhase);
    final completer = Completer<MealPlanFull>();
    completers.add(completer);
    return completer.future;
  }
}

/// Lets the initial seed save (done directly by the test, before the widget
/// tree exists) succeed normally, but fails every save after that - so a
/// test can exercise a "Save as default" tap's own repository call failing
/// without also breaking the setup that seeds the starting config.
class _FailingSaveMealPlanConfigRepository extends MealPlanConfigRepository {
  int _saveCount = 0;

  @override
  Future<void> save(MealPlanConfig config) async {
    _saveCount++;
    if (_saveCount > 1) throw Exception('boom');
    return super.save(config);
  }
}

/// Moves from the ingredients step to the recipes step, first choosing a
/// pantry carb (Quinoa) for any meal that doesn't have one yet - every meal
/// needs a carb before the ingredients can be confirmed.
Future<void> _confirmIngredients(WidgetTester tester) async {
  // Tall enough for a whole ingredients card.
  tester.view.physicalSize = const Size(800, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpAndSettle();
  // One meal is shown at a time: step to each through its picker tile.
  for (var i = 0; ; i++) {
    final tile = find.byKey(ValueKey('review-step-$i'));
    if (tile.evaluate().isEmpty) break;
    final chooseCarb = find.byKey(ValueKey('choose-carb-$i'));
    if (chooseCarb.evaluate().isEmpty) {
      await tester.tap(tile);
      await tester.pumpAndSettle();
    }
    if (chooseCarb.evaluate().isEmpty) continue;
    await _tapVisible(tester, chooseCarb);
    await tester.tap(find.widgetWithText(ActionChip, 'Quinoa'));
    await tester.pumpAndSettle();
  }
  await tester.tap(find.text('Confirm ingredients'));
  await tester.pumpAndSettle();
}

/// Confirms the "Anything specific?" dialog every suggestion or recipe button opens,
/// optionally typing [request] first. Leaves the suggestion call itself
/// un-pumped, so a test can still look at its pending state.
Future<void> _confirmSuggestion(WidgetTester tester, [String request = '']) async {
  await tester.pumpAndSettle();
  final dialog = find.byType(SuggestionRequestDialog);
  if (request.isNotEmpty) await tester.enterText(find.descendant(of: dialog, matching: find.byType(TextField)), request);
  // The confirm button: "Suggest", or "Generate" for a recipe.
  await tester.tap(find.descendant(of: dialog, matching: find.byWidgetPredicate((widget) => widget is FilledButton)));
}

/// A viewport tall enough for every meal's ingredients card to be built.
void _useTallView(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 4000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// The ingredients step's row for the item named [name] in slot [index].
Finder _anchor(int index, String name) => find.byKey(ValueKey('anchor-$index-$name'));

/// Taps [finder] after scrolling it into view - the ingredient cards are tall.
Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Finds [finder] inside the ingredients step's card for slot [index].
Finder _inIngredientCard(int index, Finder finder) =>
    find.descendant(of: find.byKey(ValueKey('ingredients-slot-$index')), matching: finder);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('falls back to default scraper/extraction/config services when none are provided', (tester) async {
    final repository = StoreConfigRepository();
    await tester.pumpWidget(MaterialApp(home: PlanifScreen(repository: repository)));
    await tester.pumpAndSettle();

    // Never taps "Fetch deals" - just confirms the widget builds fine off
    // its own default-constructed services, without a fake standing in.
    expect(find.textContaining('Press "Fetch'), findsOneWidget);
  });

  testWidgets('steps forward to browse once deals are fetched, and back to fetch on demand', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Home is the flow's true root - nothing to pop back to yet.
    expect(find.byType(BackButton), findsNothing);

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // A completed fetch pushes a real Deals screen - the deal is visible
    // there, and Home's own fetch button is off screen underneath it.
    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Fetch deals'), findsNothing);
    expect(find.byType(BackButton), findsOneWidget);

    // Popping (the platform back button/gesture, same as tapping this
    // default AppBar arrow) returns to Home - which now offers to continue
    // instead of the bare "Fetch deals" prompt, since there's something to
    // resume into.
    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsNothing);
    expect(find.text('Continue planning'), findsOneWidget);
    expect(find.text('Fetch deals'), findsNothing);
  });

  testWidgets('groups results into category sections with a cover-page marker', (tester) async {
    // Tall enough that every section/row is mounted without needing to
    // scroll - find.* only sees widgets that are actually built.
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [
      StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga'),
      StoreConfig(id: 'metro', name: 'Metro', flyerUrl: 'https://example.com/metro'),
    ]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'irrelevant - extraction is faked')],
    });

    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Poulet rôti',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Brocoli frais',
          price: '2.49\$',
          unit: 'lb',
          category: DealCategory.vegetables,
          storeName: 'IGA',
          pageIndex: 2,
        ),
        DealItem(
          name: 'Pain baguette',
          price: '1.99\$',
          unit: '',
          category: DealCategory.carbs,
          storeName: 'IGA',
          pageIndex: 2,
        ),
        DealItem(
          name: 'Papier essuie-tout',
          price: '4.99\$',
          unit: '',
          category: DealCategory.uncategorized,
          storeName: 'IGA',
          pageIndex: 2,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Press "Fetch'), findsOneWidget);

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // Once loaded, the per-store status collapses to a compact summary
    // chip per store instead of a full status row each.
    expect(find.text('IGA · 4'), findsOneWidget);
    expect(find.text('Metro · failed, tap to retry'), findsOneWidget);

    expect(find.text('Protein'), findsOneWidget);
    expect(find.text('Vegetables'), findsOneWidget);
    expect(find.text('Carbs'), findsOneWidget);
    expect(find.text('Uncategorized'), findsOneWidget);

    expect(find.text('Poulet rôti'), findsOneWidget);
    expect(find.text('Brocoli frais'), findsOneWidget);
    expect(find.text('Pain baguette'), findsOneWidget);
    expect(find.text('Papier essuie-tout'), findsOneWidget);

    expect(find.text('COVER'), findsOneWidget);
    expect(find.text('2.49\$/lb'), findsOneWidget);

    // The filter sheet's category filter covers every category present,
    // including uncategorized - not just the three named ones.
    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ChoiceChip, 'Uncategorized'), findsOneWidget);
  });

  testWidgets(
    'tapping an item cycles its preference, updates the summary, and survives reopening the screen from cache',
    (tester) async {
      final repository = StoreConfigRepository();
      await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');

      final scraper = _FakePagesScraper({
        'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      });
      final extraction = _FakeExtractionService({
        'IGA': () async => const [
          DealItem(
            name: 'Poulet',
            price: '3.99\$',
            unit: '',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: 2,
          ),
        ],
      });
      final preferenceRepository = DealPreferenceRepository();

      Future<void> pumpScreen() => tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            scraperService: scraper,
            extractionService: extraction,
            aiConfigRepository: aiConfigRepo,
            preferenceRepository: preferenceRepository,
          ),
        ),
      );

      await pumpScreen();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Fetch deals'));
      await tester.pumpAndSettle();

      // The priority/excluded summary is always visible in the app bar -
      // no need to open the filter sheet to see it.
      expect(find.text('0 priority, 0 excluded'), findsOneWidget);

      // neutral -> priority
      await tester.tap(find.text('Poulet'));
      await tester.pumpAndSettle();
      expect(find.text('1 priority, 0 excluded'), findsOneWidget);
      expect(find.byIcon(Icons.star), findsOneWidget);

      // priority -> excluded
      await tester.tap(find.text('Poulet'));
      await tester.pumpAndSettle();
      expect(find.text('0 priority, 1 excluded'), findsOneWidget);
      expect(find.byIcon(Icons.star), findsNothing);

      expect(await preferenceRepository.loadAll(), {'IGA::Poulet::3.99\$::': DealPreference.excluded});

      // Reopening the screen (a fresh State, as if the app were relaunched)
      // shows Home's "Continue planning" resume card - tapping it shows the
      // cached items with the persisted exclusion still applied, no
      // "Fetch deals" tap needed. Pumping an unrelated widget first fully
      // unmounts PlanifScreen so the next pumpScreen() creates a brand new
      // State (and re-runs initState) instead of Flutter's element diffing
      // reusing the existing one in place.
      await tester.pumpWidget(Container());
      await pumpScreen();
      await tester.pumpAndSettle();
      expect(find.text('Continue planning'), findsOneWidget);
      await tester.tap(find.text('Continue planning'));
      await tester.pumpAndSettle();
      expect(find.text('Poulet'), findsOneWidget);
      expect(find.text('0 priority, 1 excluded'), findsOneWidget);

      // Explicitly reloading (popping back to Home, then "Start a new
      // plan") is a deliberate reset: it clears the persisted
      // priority/excluded selections rather than re-applying them to the
      // freshly fetched items.
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start a new plan'));
      await tester.pumpAndSettle();
      expect(find.text('0 priority, 0 excluded'), findsOneWidget);
      expect(await preferenceRepository.loadAll(), isEmpty);
    },
  );

  testWidgets('shows a reminder instead of silently doing nothing when previewing cached items with no API key set', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    // No API key saved this time - the cache was populated by an earlier
    // session/browser profile that did have one configured.
    final cacheRepository = DealCacheRepository();
    await cacheRepository.save(const [
      DealItem(
        name: 'Poulet',
        price: '3.99\$',
        unit: '',
        category: DealCategory.protein,
        storeName: 'IGA',
        pageIndex: 1,
      ),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(repository: repository, cacheRepository: cacheRepository),
      ),
    );
    await tester.pumpAndSettle();

    // Home offers to continue straight to the cached items - tapping it
    // shows the deal and the preview FAB, even though no API key is
    // configured for this session.
    expect(find.text('Continue planning'), findsOneWidget);
    await tester.tap(find.text('Continue planning'));
    await tester.pumpAndSettle();
    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Preview meal plan'), findsOneWidget);

    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();

    expect(find.text('Set your Google AI API key in Config first.'), findsOneWidget);
  });

  testWidgets('shows a freshness note on the Home resume card for deals just fetched live', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // Pop back to Home - that's where the freshness note lives, on the
    // resume card that decides "Continue planning" vs "Start a new plan".
    await tester.pageBack();
    await tester.pumpAndSettle();

    expect(find.text('Continue planning'), findsOneWidget);
    expect(find.text('Started just now'), findsOneWidget);
  });

  testWidgets('warns on the Home resume card when cached deals are older than a week', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final cacheRepository = DealCacheRepository();
    await cacheRepository.save(const [
      DealItem(
        name: 'Poulet',
        price: '3.99\$',
        unit: '',
        category: DealCategory.protein,
        storeName: 'IGA',
        pageIndex: 1,
      ),
    ]);
    // Backdate the fetched-at timestamp save() just recorded, to simulate a
    // cache from an expired flyer week.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(
      'deal_cache_fetched_at',
      DateTime.now().subtract(const Duration(days: 9)).millisecondsSinceEpoch,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(repository: repository, cacheRepository: cacheRepository),
      ),
    );
    await tester.pumpAndSettle();

    // Home shows the resume card straight away once the cache loads - no
    // navigation needed to see the warning.
    expect(find.text('Continue planning'), findsOneWidget);
    expect(find.textContaining('Started 9d ago - may be outdated'), findsOneWidget);
  });

  testWidgets('shows resolved and failed rows in the full list while another store is still fetching', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [
      StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga'),
      StoreConfig(id: 'metro', name: 'Metro', flyerUrl: 'https://example.com/metro'),
      StoreConfig(id: 'maxi', name: 'Maxi', flyerUrl: 'https://example.com/maxi'),
    ]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      'metro': const [FlyerPage(pageNumber: 1, altText: 'x')],
      'maxi': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });

    // A Completer that never resolves on its own lets the test hold Maxi's
    // extraction call open indefinitely, so _hasRun stays false and the
    // full per-store list (not the collapsed summary) stays on screen
    // while IGA and Metro have already settled to done/failed -
    // deterministically, with no race against how fast the fakes finish.
    final maxiCompleter = Completer<List<DealItem>>();
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
      'Metro': () async => throw Exception('HTTP 500'),
      'Maxi': () => maxiCompleter.future,
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('1 items'), findsOneWidget);
    expect(find.text('HTTP 500'), findsOneWidget);
    expect(find.text('Fetching…'), findsWidgets);
    expect(find.text('IGA · 1'), findsNothing);

    maxiCompleter.complete(const [
      DealItem(
        name: 'Fromage',
        price: '6.99\$',
        unit: '',
        category: DealCategory.protein,
        storeName: 'Maxi',
        pageIndex: 1,
      ),
    ]);
    await tester.pumpAndSettle();

    expect(find.text('IGA · 1'), findsOneWidget);
    expect(find.text('Metro · failed, tap to retry'), findsOneWidget);
    expect(find.text('Maxi · 1'), findsOneWidget);
  });

  testWidgets('filters the results list down to a single retailer', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [
      StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga'),
      StoreConfig(id: 'maxi', name: 'Maxi', flyerUrl: 'https://example.com/maxi'),
    ]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      'maxi': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });

    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
      'Maxi': () async => const [
        DealItem(
          name: 'Fromage',
          price: '6.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'Maxi',
          pageIndex: 1,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Fromage'), findsOneWidget);

    // The store filter now lives in the filter sheet (opened via the app
    // bar's filter icon) instead of an always-on row.
    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'IGA'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(200, 50));
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Fromage'), findsNothing);

    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(200, 50));
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Fromage'), findsOneWidget);
  });

  testWidgets('filters the results list down to a single category', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });

    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Pain baguette',
          price: '1.99\$',
          unit: '',
          category: DealCategory.carbs,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Pain baguette'), findsOneWidget);

    // The category filter lives in the filter sheet, same as the store
    // filter - picking "Carbs" there narrows the list, it doesn't just
    // scroll to it.
    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'Carbs'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(200, 50));
    await tester.pumpAndSettle();

    expect(find.text('Pain baguette'), findsOneWidget);
    expect(find.text('Poulet'), findsNothing);

    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(200, 50));
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Pain baguette'), findsOneWidget);
  });

  testWidgets('does not show a filter row when only one retailer has results', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // The store filter now lives in the filter sheet - open it to check
    // there's nothing to select from with only one retailer.
    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    expect(find.byType(ChoiceChip), findsNothing);
  });

  testWidgets('shows an empty state when nothing could be parsed', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({'IGA': () async => throw Exception('boom')});

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(find.text('No items found.'), findsOneWidget);
  });

  testWidgets('shows a message and does not fetch when no API key is configured', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService(const {});

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: AiConfigRepository(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(find.text('Set your Google AI API key in Config first.'), findsOneWidget);
    expect(find.textContaining('Press "Fetch'), findsOneWidget);
  });

  testWidgets('prompts for the next model when still rate limited, and continues with it', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    await aiConfigRepo.saveModels(['model-a', 'model-b']);

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeModelAwareExtractionService((model, storeName) async {
      if (model == 'model-a') throw RateLimitedException(model);
      return [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: storeName,
          pageIndex: 1,
        ),
      ];
    });

    String? promptedCurrent;
    String? promptedNext;
    var promptCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          rateLimitWait: Duration.zero,
          rateLimitPrompt: (context, {required currentModel, nextModel}) async {
            promptCalls++;
            promptedCurrent = currentModel;
            promptedNext = nextModel;
            return RateLimitChoice.nextModel;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(promptCalls, 1);
    expect(promptedCurrent, 'model-a');
    expect(promptedNext, 'model-b');
    expect(find.text('Poulet'), findsOneWidget);
  });

  testWidgets('offers only retrySame when the last configured model is still rate limited', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    await aiConfigRepo.saveModels(['only-model']);

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });

    var attempts = 0;
    final extraction = _FakeModelAwareExtractionService((model, storeName) async {
      attempts++;
      if (attempts <= 2) throw RateLimitedException(model);
      return [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: storeName,
          pageIndex: 1,
        ),
      ];
    });

    String? promptedCurrent;
    Object? promptedNext = 'not called';

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          rateLimitWait: Duration.zero,
          rateLimitPrompt: (context, {required currentModel, nextModel}) async {
            promptedCurrent = currentModel;
            promptedNext = nextModel;
            return RateLimitChoice.retrySame;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(promptedCurrent, 'only-model');
    expect(promptedNext, isNull);
    expect(attempts, 3);
    expect(find.text('Poulet'), findsOneWidget);
  });

  testWidgets('retries a single failed store without re-fetching the others', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [
      StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga'),
      StoreConfig(id: 'metro', name: 'Metro', flyerUrl: 'https://example.com/metro'),
    ]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      'metro': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });

    var igaAttempts = 0;
    final extraction = _FakeExtractionService({
      'IGA': () async {
        igaAttempts++;
        if (igaAttempts == 1) throw Exception('boom');
        return const [
          DealItem(
            name: 'Poulet',
            price: '3.99\$',
            unit: '',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: 1,
          ),
        ];
      },
      'Metro': () async => const [
        DealItem(
          name: 'Fromage',
          price: '6.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'Metro',
          pageIndex: 1,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(find.text('IGA · failed, tap to retry'), findsOneWidget);
    expect(find.text('Metro · 1'), findsOneWidget);
    expect(find.text('Fromage'), findsOneWidget);
    expect(find.text('Poulet'), findsNothing);

    await tester.tap(find.text('IGA · failed, tap to retry'));
    await tester.pumpAndSettle();

    expect(igaAttempts, 2);
    expect(find.text('IGA · 1'), findsOneWidget);
    expect(find.text('Metro · 1'), findsOneWidget);
    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Fromage'), findsOneWidget);
  });

  testWidgets('shows a retrying chip while a single store retries, and resolves once it completes', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });

    var attempts = 0;
    final retryCompleter = Completer<List<DealItem>>();
    final extraction = _FakeExtractionService({
      'IGA': () async {
        attempts++;
        if (attempts == 1) throw Exception('boom');
        return retryCompleter.future;
      },
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    expect(find.text('IGA · failed, tap to retry'), findsOneWidget);

    await tester.tap(find.text('IGA · failed, tap to retry'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('IGA · retrying…'), findsOneWidget);

    retryCompleter.complete(const [
      DealItem(
        name: 'Poulet',
        price: '3.99\$',
        unit: '',
        category: DealCategory.protein,
        storeName: 'IGA',
        pageIndex: 1,
      ),
    ]);
    await tester.pumpAndSettle();

    // The retry finishing shows the item and reverts the chip to normal.
    // (The retried item itself landing back in the results is covered by
    // "retries a single failed store without re-fetching the others".)
    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('IGA · 1'), findsOneWidget);
    expect(find.text('IGA · retrying…'), findsNothing);
  });

  testWidgets(
    'a retry that fails again stays marked failed, and a later successful retry re-applies saved preferences',
    (tester) async {
      final repository = StoreConfigRepository();
      await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');

      final preferenceRepository = DealPreferenceRepository();
      // Saved ahead of the item ever having been fetched successfully - a
      // retry that finally succeeds should still apply it, same as any
      // other fetch.
      await preferenceRepository.setPreference('IGA::Poulet::3.99\$::', DealPreference.priority);

      var attempts = 0;
      final extraction = _FakeExtractionService({
        'IGA': () async {
          attempts++;
          if (attempts < 3) throw Exception('boom');
          return const [
            DealItem(
              name: 'Poulet',
              price: '3.99\$',
              unit: '',
              category: DealCategory.protein,
              storeName: 'IGA',
              pageIndex: 1,
            ),
          ];
        },
      });

      await tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            scraperService: _FakePagesScraper({
              'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
            }),
            extractionService: extraction,
            aiConfigRepository: aiConfigRepo,
            preferenceRepository: preferenceRepository,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Fetch deals'));
      await tester.pumpAndSettle();
      expect(find.text('IGA · failed, tap to retry'), findsOneWidget);

      // First retry (attempt 2) fails again - still marked failed, not
      // stuck on a spinner or silently showing stale data.
      await tester.tap(find.text('IGA · failed, tap to retry'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(find.text('IGA · failed, tap to retry'), findsOneWidget);

      // Second retry (attempt 3) succeeds, and the preference saved before
      // any successful fetch is applied to the newly-arrived item.
      await tester.tap(find.text('IGA · failed, tap to retry'));
      await tester.pumpAndSettle();
      expect(attempts, 3);
      expect(find.text('Poulet'), findsOneWidget);
      expect(find.text('1 priority, 0 excluded'), findsOneWidget);
      expect(find.byIcon(Icons.star), findsOneWidget);
    },
  );

  testWidgets('prompts for the next model when a retried store is still rate limited, and continues with it', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    await aiConfigRepo.saveModels(['model-a', 'model-b']);

    // Fails outright (not rate limited) on the initial fetch, then rate
    // limits once on the retry - a distinct call site from the initial
    // fetch's own rate-limit handling.
    var attempts = 0;
    final extraction = _FakeModelAwareExtractionService((model, storeName) async {
      attempts++;
      if (attempts == 1) throw Exception('boom');
      if (model == 'model-a') throw RateLimitedException(model);
      return [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: storeName,
          pageIndex: 1,
        ),
      ];
    });

    var promptCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: _FakePagesScraper({
            'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
          }),
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          rateLimitWait: Duration.zero,
          rateLimitPrompt: (context, {required currentModel, nextModel}) async {
            promptCalls++;
            return RateLimitChoice.nextModel;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    expect(find.text('IGA · failed, tap to retry'), findsOneWidget);
    expect(promptCalls, 0, reason: 'a plain failure is not a rate limit');

    await tester.tap(find.text('IGA · failed, tap to retry'));
    await tester.pumpAndSettle();

    expect(promptCalls, 1);
    expect(find.text('Poulet'), findsOneWidget);
  });

  testWidgets('splits a store with more pages than maxPagesPerCall into multiple extraction calls', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final pageCount = AiDealExtractionService.maxPagesPerCall + 2;
    final scraper = _FakePagesScraper({
      'iga': List.generate(pageCount, (i) => FlyerPage(pageNumber: i + 1, altText: 'Item $i')),
    });

    final chunkSizes = <int>[];
    final extraction = _FakeChunkAwareExtractionService((pages, callNumber) async {
      chunkSizes.add(pages.length);
      return [
        DealItem(
          name: 'Item $callNumber',
          price: '1.00\$',
          unit: '',
          category: DealCategory.uncategorized,
          storeName: 'IGA',
          pageIndex: pages.first.pageNumber,
        ),
      ];
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(chunkSizes, [AiDealExtractionService.maxPagesPerCall, 2]);
    expect(find.text('IGA · 2'), findsOneWidget);
  });

  testWidgets("keeps an earlier chunk's items when a later chunk fails outright", (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final pageCount = AiDealExtractionService.maxPagesPerCall + 2;
    final scraper = _FakePagesScraper({
      'iga': List.generate(pageCount, (i) => FlyerPage(pageNumber: i + 1, altText: 'Item $i')),
    });

    final extraction = _FakeChunkAwareExtractionService((pages, callNumber) async {
      if (callNumber == 1) {
        return [
          DealItem(
            name: 'Poulet',
            price: '3.99\$',
            unit: '',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: pages.first.pageNumber,
          ),
        ];
      }
      throw Exception('boom');
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // The whole store is still reported as failed (chunk 2 never completed)
    // but chunk 1's already-extracted item isn't thrown away, and the chip
    // says so rather than reading as if nothing came of it.
    expect(find.text('IGA · 1 kept, failed, tap to retry'), findsOneWidget);
    expect(find.text('Poulet'), findsOneWidget);
  });

  testWidgets('shows the partial item count on a failed row while another store is still fetching', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [
      StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga'),
      StoreConfig(id: 'maxi', name: 'Maxi', flyerUrl: 'https://example.com/maxi'),
    ]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final pageCount = AiDealExtractionService.maxPagesPerCall + 2;
    final scraper = _FakePagesScraper({
      'iga': List.generate(pageCount, (i) => FlyerPage(pageNumber: i + 1, altText: 'Item $i')),
      'maxi': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });

    // Holding Maxi open (same technique as the test above) keeps _hasRun
    // false, so the full per-store list (_buildStatusRow), not the
    // collapsed summary chips, is what's on screen once IGA fails.
    final maxiCompleter = Completer<List<DealItem>>();
    final extraction = _FakeMultiStoreChunkAwareExtractionService({
      'IGA': (pages, callNumber) async {
        if (callNumber == 1) {
          return [
            DealItem(
              name: 'Poulet',
              price: '3.99\$',
              unit: '',
              category: DealCategory.protein,
              storeName: 'IGA',
              pageIndex: pages.first.pageNumber,
            ),
          ];
        }
        throw Exception('boom');
      },
      'Maxi': (pages, callNumber) => maxiCompleter.future,
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('1 items kept, then failed: boom'), findsOneWidget);
  });

  testWidgets('does not resend an earlier chunk when a later chunk needs a rate-limit retry', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final pageCount = AiDealExtractionService.maxPagesPerCall + 2;
    final scraper = _FakePagesScraper({
      'iga': List.generate(pageCount, (i) => FlyerPage(pageNumber: i + 1, altText: 'Item $i')),
    });

    final chunkPageCounts = <int>[];
    final extraction = _FakeChunkAwareExtractionService((pages, callNumber) async {
      chunkPageCounts.add(pages.length);
      // Call 1 is chunk 1, and succeeds immediately. Call 2 is chunk 2's
      // first attempt, which is rate limited; call 3 is chunk 2's automatic
      // cooldown retry, which succeeds.
      if (callNumber == 2) throw RateLimitedException('model-a');
      return [
        DealItem(
          name: 'Item $callNumber',
          price: '1.00\$',
          unit: '',
          category: DealCategory.uncategorized,
          storeName: 'IGA',
          pageIndex: pages.first.pageNumber,
        ),
      ];
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          rateLimitWait: Duration.zero,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // Chunk 1's page count (maxPagesPerCall) appears exactly once - it's
    // never resent just because chunk 2 needed a retry.
    expect(chunkPageCounts, [AiDealExtractionService.maxPagesPerCall, 2, 2]);
    expect(find.text('IGA · 2'), findsOneWidget);
  });

  testWidgets('carries a model switch forward to later chunks instead of re-trying a skipped model', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    await aiConfigRepo.saveModels(['model-a', 'model-b']);

    // Two equal chunks, so a second chunk actually happens.
    final pageCount = AiDealExtractionService.maxPagesPerCall * 2;
    final scraper = _FakePagesScraper({
      'iga': List.generate(pageCount, (i) => FlyerPage(pageNumber: i + 1, altText: 'Item $i')),
    });

    final modelAttempts = <String, int>{};
    var promptCalls = 0;
    final extraction = _FakeModelAwareExtractionService((model, storeName) async {
      modelAttempts[model] = (modelAttempts[model] ?? 0) + 1;
      // model-a is permanently rate limited; model-b always works.
      if (model == 'model-a') throw RateLimitedException(model);
      return [
        DealItem(
          name: 'Item ${modelAttempts[model]}',
          price: '1.00\$',
          unit: '',
          category: DealCategory.uncategorized,
          storeName: storeName,
          pageIndex: 1,
        ),
      ];
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          rateLimitWait: Duration.zero,
          rateLimitPrompt: (context, {required currentModel, nextModel}) async {
            promptCalls++;
            return RateLimitChoice.nextModel;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // Chunk 1 hits model-a twice (initial + automatic cooldown retry) before
    // the user is asked once and switches to model-b. Chunk 2 should start
    // straight from model-b - if it forgot the switch and started over at
    // model-a, model-a would be attempted twice more and the user would be
    // asked a second time.
    expect(modelAttempts['model-a'], 2);
    expect(modelAttempts['model-b'], 2);
    expect(promptCalls, 1);
    expect(find.text('IGA · 2'), findsOneWidget);
  });

  testWidgets('resets the store filter when a retry drops the filtered store to zero items', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [
      StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga'),
      StoreConfig(id: 'metro', name: 'Metro', flyerUrl: 'https://example.com/metro'),
    ]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final pageCount = AiDealExtractionService.maxPagesPerCall + 2;
    final scraper = _FakePagesScraper({
      'iga': List.generate(pageCount, (i) => FlyerPage(pageNumber: i + 1, altText: 'Item $i')),
      'metro': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });

    final extraction = _FakeMultiStoreChunkAwareExtractionService({
      'IGA': (pages, callNumber) async {
        // Initial fetch: chunk 1 succeeds, chunk 2 fails outright, leaving
        // IGA with one partial item.
        if (callNumber == 1) {
          return [
            DealItem(
              name: 'Poulet',
              price: '3.99\$',
              unit: '',
              category: DealCategory.protein,
              storeName: 'IGA',
              pageIndex: pages.first.pageNumber,
            ),
          ];
        }
        if (callNumber == 2) throw Exception('boom');
        // Retry: both chunks now succeed, but with nothing to report.
        return const [];
      },
      'Metro': (pages, callNumber) async => [
        DealItem(
          name: 'Fromage',
          price: '6.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'Metro',
          pageIndex: pages.first.pageNumber,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // Both stores have items, so the filter sheet's store row has something
    // to select from.
    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Fromage'), findsOneWidget);

    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'IGA'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(200, 50));
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Fromage'), findsNothing);

    await tester.tap(find.text('IGA · 1 kept, failed, tap to retry'));
    await tester.pumpAndSettle();

    // The retry left IGA with zero items, so filtering to "IGA" would show
    // nothing with no way back - the filter should have reset instead.
    expect(find.text('Fromage'), findsOneWidget);
  });

  testWidgets('resets the category filter when a retry drops the filtered category to zero items', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final pageCount = AiDealExtractionService.maxPagesPerCall + 2;
    final scraper = _FakePagesScraper({
      'iga': List.generate(pageCount, (i) => FlyerPage(pageNumber: i + 1, altText: 'Item $i')),
    });

    final extraction = _FakeChunkAwareExtractionService((pages, callNumber) async {
      // Initial fetch: chunk 1 returns both categories, chunk 2 fails
      // outright, leaving IGA "failed" with 2 items kept.
      if (callNumber == 1) {
        return [
          DealItem(
            name: 'Poulet',
            price: '3.99\$',
            unit: '',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: pages.first.pageNumber,
          ),
          DealItem(
            name: 'Pain baguette',
            price: '1.99\$',
            unit: '',
            category: DealCategory.carbs,
            storeName: 'IGA',
            pageIndex: pages.first.pageNumber,
          ),
        ];
      }
      if (callNumber == 2) throw Exception('boom');
      // Retry: only the carbs item comes back this time.
      if (callNumber == 3) {
        return [
          DealItem(
            name: 'Pain baguette',
            price: '1.99\$',
            unit: '',
            category: DealCategory.carbs,
            storeName: 'IGA',
            pageIndex: pages.first.pageNumber,
          ),
        ];
      }
      return const [];
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Pain baguette'), findsOneWidget);

    await tester.tap(find.byTooltip('Filters'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'Protein'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(200, 50));
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsOneWidget);
    expect(find.text('Pain baguette'), findsNothing);

    await tester.tap(find.text('IGA · 2 kept, failed, tap to retry'));
    await tester.pumpAndSettle();

    // The retry left IGA with no protein items, so filtering to "Protein"
    // would show nothing with no way back - the filter should have reset
    // instead, so the carbs item that came back is visible again.
    expect(find.text('Pain baguette'), findsOneWidget);
  });

  testWidgets('generates a meal plan preview, swaps an anchor item, then generates the full meal plan', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Ground pork',
          price: '4.49\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    final generationService = _FakeGenerationService(
      (slots, items) async => MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: slots.single.mealType,
            protein: slots.single.protein,
            count: slots.single.count,
            portionsPerMeal: slots.single.portionsPerMeal,
            proteinComponent: const MealComponent(
              type: MealComponentType.link,
              name: 'Slow-roasted pulled pork',
              recipeUrl: 'https://example.com/pulled-pork',
              usesWeeklyDeal: true,
              dealItems: [AnchorItem(name: 'Ground pork', store: 'IGA')],
            ),
            carbComponent: const MealComponent(
              type: MealComponentType.coveredByProtein,
              name: 'Buns (included in the pulled pork recipe)',
              recipeUrl: 'https://example.com/pulled-pork',
              usesWeeklyDeal: false,
            ),
            vegetableComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Steamed green beans',
              note: 'Steam 5 min, toss with butter.',
              usesWeeklyDeal: false,
            ),
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    expect(find.text('Preview meal plan'), findsOneWidget);

    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    expect(find.text('Lunch · meat'), findsOneWidget);
    expect(find.text('15 portions'), findsOneWidget);
    // The ingredients step comes first, on its own: no recipe action yet.
    expect(find.text('Ingredients'), findsOneWidget);
    // The chicken sits on the Protein row, with its store and price below.
    expect(
      find.descendant(of: find.byKey(const ValueKey('role-0-protein')), matching: _anchor(0, 'Chicken thighs')),
      findsOneWidget,
    );
    expect(find.text('IGA · 3.99\$/lb'), findsOneWidget);
    expect(find.text('Big-batch chicken thigh stir-fry.'), findsOneWidget);
    expect(find.text('Generate recipe'), findsNothing);

    // Swap the protein for another available deal item.
    await tester.tap(_anchor(0, 'Chicken thighs'));
    await tester.pumpAndSettle();
    expect(find.text('Swap the protein'), findsOneWidget);

    await tester.tap(find.text('Ground pork'));
    await tester.pumpAndSettle();

    expect(_anchor(0, 'Ground pork'), findsOneWidget);
    expect(find.textContaining('Chicken thighs'), findsNothing);

    await _confirmIngredients(tester);
    expect(find.text('Recipes'), findsOneWidget);
    // The confirmed items are shown read-only above the recipe.
    expect(find.text('Ground pork · IGA'), findsOneWidget);
    expect(find.byType(InputChip), findsNothing);

    // The recipe button asks for an optional request first; Cancel generates nothing.
    await tester.tap(find.text('Generate recipe'));
    await tester.pumpAndSettle();
    expect(find.text('Generate the recipe'), findsOneWidget);
    expect(find.text('Something spicy'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Slow-roasted pulled pork'), findsNothing);

    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester, 'Something spicy');
    await tester.pumpAndSettle();

    // The recipe renders on the card under the confirmed items, and this is
    // the only slot, so the bar now offers to save.
    expect(find.text('Slow-roasted pulled pork'), findsOneWidget);
    expect(find.text('https://example.com/pulled-pork'), findsOneWidget);
    // What was typed went with the recipe request.
    expect(generationService.requests, ['Something spicy']);
    expect(find.text("This week's deal"), findsOneWidget);
    // Once on the card's deal items, once on the recipe's own badge.
    expect(find.text('Ground pork · IGA'), findsNWidgets(2));
    expect(find.text('This recipe already includes the carb — see above.'), findsOneWidget);
    // The vegetable side has no deal item of its own, so the tile falls
    // back to the same name the card shows - hence twice here.
    expect(find.text('Steamed green beans'), findsNWidgets(2));
    expect(find.text('Steam 5 min, toss with butter.'), findsOneWidget);
    expect(find.text("Save this week's plan"), findsOneWidget);

    // Back from recipes returns to the ingredients step, recipe kept.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Ingredients'), findsOneWidget);
    expect(find.text('Recipe ready - changing these items discards it.'), findsOneWidget);

    // Backing all the way out (the platform back gesture, same as tapping
    // the app bar's own arrow) through Structure and Deals to Home doesn't
    // lose anything - the recipe was autosaved as a draft along the way, so
    // Home's "Continue planning" resumes directly back into it.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('What to plan'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Ground pork'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();

    // It was left on the ingredients step, so it resumes there, with the
    // recipe still there one step on.
    expect(find.text('Ingredients to confirm for 1 meal'), findsOneWidget);
    await tester.tap(find.text('Continue planning'));
    await tester.pumpAndSettle();
    expect(find.text('Recipe ready - changing these items discards it.'), findsOneWidget);
    await _confirmIngredients(tester);
    expect(find.text('Slow-roasted pulled pork'), findsOneWidget);
  });

  testWidgets('saves the full plan to history as this week\'s entry, overwriting on a second save', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    final generationService = _FakeGenerationService(
      (slots, items) async => MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: slots.single.mealType,
            protein: slots.single.protein,
            count: slots.single.count,
            portionsPerMeal: slots.single.portionsPerMeal,
            proteinComponent: const MealComponent(
              type: MealComponentType.link,
              name: 'General Tao Chicken',
              usesWeeklyDeal: true,
              dealItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            ),
            carbComponent: const MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
            vegetableComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Broccoli',
              usesWeeklyDeal: false,
            ),
          ),
        ],
      ),
    );

    final mealHistoryRepository = MealHistoryRepository();

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
          mealHistoryRepository: mealHistoryRepository,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();
    await _confirmIngredients(tester);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(find.text('Save this week\'s plan'), findsOneWidget);
    await tester.tap(find.text('Save this week\'s plan'));
    await tester.pumpAndSettle();

    expect(find.text('Saved this week\'s plan to history.'), findsOneWidget);
    final saved = await mealHistoryRepository.loadAll();
    expect(saved.length, 1);
    expect(saved.single.slots.single.recipeName, 'General Tao Chicken');

    // Changing the plan after saving it makes it a draft again.
    expect(await MealPlanDraftRepository().load(), isNull);
    await tester.tap(find.text('Regenerate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();
    expect(await MealPlanDraftRepository().load(), isNotNull);

    // Saving again for the same week overwrites rather than adding a second
    // entry - simulated here by writing directly with the same weekId a
    // regenerated plan would also resolve to (isoWeekId of "now").
    await tester.tap(find.text('Save this week\'s plan'));
    await tester.pumpAndSettle();

    final savedAgain = await mealHistoryRepository.loadAll();
    expect(savedAgain.length, 1);

    // The plan is done: back leaves the screen (to the structure step)
    // instead of stepping back to the ingredients and saving the finished
    // plan as a draft again, so Home won't offer to continue it.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('What to plan'), findsOneWidget);
    expect(await MealPlanDraftRepository().load(), isNull);
  });

  testWidgets('extracts and shows the ingredient list from the full plan', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    final generationService = _FakeGenerationService(
      (slots, items) async => MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: slots.single.mealType,
            protein: slots.single.protein,
            count: slots.single.count,
            portionsPerMeal: slots.single.portionsPerMeal,
            proteinComponent: const MealComponent(
              type: MealComponentType.aiRecipe,
              name: 'Chicken stir-fry',
              ingredients: [Ingredient(name: 'Chicken thighs', amount: '1.5 kg')],
              usesWeeklyDeal: true,
              dealItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            ),
            carbComponent: const MealComponent(
              type: MealComponentType.coveredByProtein,
              name: 'Rice',
              usesWeeklyDeal: false,
            ),
            vegetableComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Broccoli',
              usesWeeklyDeal: false,
            ),
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();
    await _confirmIngredients(tester);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Extract ingredient list'));
    await tester.pumpAndSettle();

    expect(find.text('Ingredient list'), findsOneWidget);
    expect(find.text('Chicken thighs — 1.5 kg'), findsOneWidget);
    // "Broccoli" also still shows in the (now-covered) picker tile and
    // review card behind the dialog, so it appears three times: tile,
    // card, and the extracted list.
    expect(find.text('Broccoli'), findsNWidgets(3));
    // The carb component is covered_by_protein, so it isn't listed
    // separately in the shopping list, and the underlying card still
    // doesn't render it by name - but the picker tile does, naming the
    // actual ingredient rather than just pointing back at the protein.
    expect(find.text('Rice'), findsOneWidget);
  });

  testWidgets('shows an error snackbar and re-enables the button when full-plan generation fails', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );
    final generationService = _FakeGenerationService((slots, items) async => throw Exception('AI API HTTP 500'));

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    await _confirmIngredients(tester);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(find.text('Could not generate this recipe: AI API HTTP 500'), findsOneWidget);
    expect(find.text('Generate recipe'), findsOneWidget);
  });

  testWidgets(
    'prompts for the next model when the full-plan generation call is still rate limited, and continues with it',
    (tester) async {
      final repository = StoreConfigRepository();
      await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');
      await aiConfigRepo.saveModels(['model-a', 'model-b']);

      final mealPlanConfigRepository = MealPlanConfigRepository();
      await mealPlanConfigRepository.save(
        const MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
        ),
      );

      final scraper = _FakePagesScraper({
        'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      });
      final extraction = _FakeExtractionService({
        'IGA': () async => const [
          DealItem(
            name: 'Chicken thighs',
            price: '3.99\$',
            unit: 'lb',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: 1,
          ),
        ],
      });

      final previewService = _FakePreviewService(
        (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: mealSlots.single.mealType,
              protein: mealSlots.single.protein,
              count: mealSlots.single.count,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Big-batch chicken thigh stir-fry.',
            ),
          ],
        ),
      );

      final generationService = _FakeModelAwareGenerationService((model) async {
        if (model == 'model-a') throw RateLimitedException(model);
        return const MealPlanFull(
          slots: [
            MealSlotFull(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 5,
              portionsPerMeal: 3,
              proteinComponent: MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Roast chicken thighs',
                note: 'Roast at 425F for 35 min.',
                usesWeeklyDeal: true,
                dealItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              ),
              carbComponent: MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
              vegetableComponent: MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Broccoli',
                usesWeeklyDeal: false,
              ),
            ),
          ],
        );
      });

      String? promptedCurrent;
      String? promptedNext;
      var promptCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            scraperService: scraper,
            extractionService: extraction,
            aiConfigRepository: aiConfigRepo,
            mealPlanConfigRepository: mealPlanConfigRepository,
            previewService: previewService,
            generationService: generationService,
            rateLimitWait: Duration.zero,
            rateLimitPrompt: (context, {required currentModel, nextModel}) async {
              promptCalls++;
              promptedCurrent = currentModel;
              promptedNext = nextModel;
              return RateLimitChoice.nextModel;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Fetch deals'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Preview meal plan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Looks good, generate preview'));
      await tester.pumpAndSettle();
      await _confirmIngredients(tester);
      await tester.tap(find.text('Generate recipe'));
      await _confirmSuggestion(tester);
      await tester.pumpAndSettle();

      expect(promptCalls, 1);
      expect(promptedCurrent, 'model-a');
      expect(promptedNext, 'model-b');
      // The picker tile shows the underlying deal item ("Chicken thighs"),
      // not the recipe's own name for the dish, so this only shows once.
      expect(find.text('Roast chicken thighs'), findsOneWidget);
    },
  );

  testWidgets('opens a recipe link via the injected launcher when tapped', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );
    final generationService = _FakeGenerationService(
      (slots, items) async => MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: slots.single.mealType,
            protein: slots.single.protein,
            count: slots.single.count,
            portionsPerMeal: slots.single.portionsPerMeal,
            proteinComponent: const MealComponent(
              type: MealComponentType.link,
              name: 'Slow-roasted pulled pork',
              recipeUrl: 'https://example.com/pulled-pork',
              usesWeeklyDeal: false,
            ),
            carbComponent: const MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
            vegetableComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Broccoli',
              usesWeeklyDeal: false,
            ),
          ),
        ],
      ),
    );

    final openedUris = <Uri>[];

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
          launchRecipeLink: (uri) async => openedUris.add(uri),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();
    await _confirmIngredients(tester);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    await tester.tap(find.text('https://example.com/pulled-pork'));
    await tester.pumpAndSettle();

    expect(openedUris, [Uri.parse('https://example.com/pulled-pork')]);
  });

  testWidgets('shows ingredients and numbered steps for an ai_recipe component', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );
    final generationService = _FakeGenerationService(
      (slots, items) async => MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: slots.single.mealType,
            protein: slots.single.protein,
            count: slots.single.count,
            portionsPerMeal: slots.single.portionsPerMeal,
            proteinComponent: const MealComponent(
              type: MealComponentType.aiRecipe,
              name: 'Big-batch chicken thigh curry',
              ingredients: [Ingredient(name: 'chicken thighs', amount: '1.5 kg')],
              instructions: ['Sear the chicken.', 'Simmer in curry sauce for 20 min.'],
              usesWeeklyDeal: true,
              dealItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            ),
            carbComponent: const MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
            vegetableComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Broccoli',
              usesWeeklyDeal: false,
            ),
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();
    await _confirmIngredients(tester);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(find.text('AI recipe'), findsOneWidget);
    expect(find.text('Ingredients'), findsOneWidget);
    expect(find.text('• chicken thighs — 1.5 kg'), findsOneWidget);
    expect(find.text('Steps'), findsOneWidget);
    expect(find.text('1. Sear the chicken.'), findsOneWidget);
    expect(find.text('2. Simmer in curry sauce for 20 min.'), findsOneWidget);
  });

  testWidgets('regenerates a single slot in the full plan without affecting other slots', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [
          MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5),
          MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 4),
        ],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Tofu',
          price: '2.29\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Lunch note.',
          ),
          MealSlotPreview(
            mealType: MealType.supper,
            protein: 'tofu',
            count: 4,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Tofu', store: 'IGA')],
            note: 'Supper note.',
          ),
        ],
      ),
    );

    // Every generation call is now for exactly one slot - the review step
    // only ever asks for the meal it's currently showing. A second call for
    // the same meal type is a regenerate, so the fake tells them apart by
    // call order per meal type rather than by how many slots were asked for
    // at once.
    final lunchCalls = <List<MealSlotPreview>>[];
    final supperCalls = <List<MealSlotPreview>>[];
    final generationService = _FakeGenerationService((slots, items) async {
      final slot = slots.single;
      if (slot.mealType == MealType.lunch) {
        lunchCalls.add(slots);
        final name = lunchCalls.length == 1 ? 'Original lunch recipe' : 'Regenerated lunch recipe';
        return MealPlanFull(
          slots: [
            MealSlotFull(
              mealType: slot.mealType,
              protein: slot.protein,
              count: slot.count,
              portionsPerMeal: slot.portionsPerMeal,
              proteinComponent: MealComponent(type: MealComponentType.simpleSide, name: name, usesWeeklyDeal: false),
              carbComponent: const MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Rice',
                usesWeeklyDeal: false,
              ),
              vegetableComponent: const MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Broccoli',
                usesWeeklyDeal: false,
              ),
            ),
          ],
        );
      }
      supperCalls.add(slots);
      return MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: slot.mealType,
            protein: slot.protein,
            count: slot.count,
            portionsPerMeal: slot.portionsPerMeal,
            proteinComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Original supper recipe',
              usesWeeklyDeal: false,
            ),
            carbComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Quinoa',
              usesWeeklyDeal: false,
            ),
            // Covered by the protein recipe, so other meals see it marked
            // as part of that dish rather than as a standalone side.
            vegetableComponent: const MealComponent(
              type: MealComponentType.coveredByProtein,
              name: 'Green beans',
              usesWeeklyDeal: false,
            ),
          ),
        ],
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    // Lunch is the first meal on the review step.
    expect(find.text('Lunch · meat'), findsOneWidget);
    await _confirmIngredients(tester);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    // Shows on the card; the picker tile shows the anchor kept on the protein.
    expect(find.text('Original lunch recipe'), findsOneWidget);
    expect(lunchCalls.length, 1);
    expect(supperCalls, isEmpty);

    // Generating lunch is told about supper - it's not generated yet, so
    // only its protein/anchors are known.
    expect(generationService.otherMealsCalls.length, 1);
    final lunchOtherMeals = generationService.otherMealsCalls[0];
    expect(lunchOtherMeals.length, 1);
    expect(lunchOtherMeals.single.mealType, MealType.supper);
    expect(lunchOtherMeals.single.protein, 'tofu');
    expect(lunchOtherMeals.single.count, greaterThan(0));
    // Tofu, plus the pantry carb chosen on the ingredients step.
    expect(lunchOtherMeals.single.anchorItems.map((a) => a.name), ['Tofu', 'Quinoa']);
    expect(lunchOtherMeals.single.recipeNames, isEmpty);

    // Move on to the supper meal (via its picker tile) and generate its
    // recipe too.
    await tester.tap(find.byKey(const ValueKey('review-step-1')));
    await tester.pumpAndSettle();
    expect(find.text('Supper · tofu'), findsOneWidget);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(find.text('Original supper recipe'), findsOneWidget);
    expect(supperCalls.length, 1);

    // Now that lunch has a recipe, generating supper is told its actual
    // component names - not just its protein/anchors.
    expect(generationService.otherMealsCalls.length, 2);
    final supperOtherMeals = generationService.otherMealsCalls[1];
    expect(supperOtherMeals.length, 1);
    expect(supperOtherMeals.single.mealType, MealType.lunch);
    expect(supperOtherMeals.single.recipeNames, ['Original lunch recipe', 'Rice', 'Broccoli']);

    // Step back to the lunch meal (via its tile) and regenerate just its
    // recipe - the supper meal (not on screen) is untouched. Both tiles
    // keep summarizing their own recipe regardless of which one is open.
    await tester.tap(find.byKey(const ValueKey('review-step-0')));
    await tester.pumpAndSettle();
    expect(find.text('Lunch · meat'), findsOneWidget);
    expect(find.text('Original lunch recipe'), findsOneWidget);

    await tester.tap(find.text('Regenerate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(lunchCalls.length, 2);
    expect(lunchCalls[1].single.mealType, MealType.lunch);
    expect(find.text('Regenerated lunch recipe'), findsOneWidget);
    expect(find.text('Original lunch recipe'), findsNothing);
    expect(supperCalls.length, 1);

    // Regenerating lunch now sees supper's finished recipe too.
    expect(generationService.otherMealsCalls.length, 3);
    expect(generationService.otherMealsCalls[2].single.recipeNames, [
      'Original supper recipe',
      'Quinoa',
      'Green beans (part of the protein recipe)',
    ]);

    await tester.tap(find.byKey(const ValueKey('review-step-1')));
    await tester.pumpAndSettle();
    expect(find.text('Original supper recipe'), findsOneWidget);
  });

  testWidgets('shows an error snackbar and re-enables the button when a full-plan slot regeneration fails', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    var generationCallCount = 0;
    final generationService = _FakeGenerationService((slots, items) async {
      generationCallCount++;
      if (generationCallCount == 1) {
        final slot = slots.single;
        return MealPlanFull(
          slots: [
            MealSlotFull(
              mealType: slot.mealType,
              protein: slot.protein,
              count: slot.count,
              portionsPerMeal: slot.portionsPerMeal,
              proteinComponent: const MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Original recipe',
                usesWeeklyDeal: false,
              ),
              carbComponent: const MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Rice',
                usesWeeklyDeal: false,
              ),
              vegetableComponent: const MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Broccoli',
                usesWeeklyDeal: false,
              ),
            ),
          ],
        );
      }
      throw Exception('AI API HTTP 500');
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();
    await _confirmIngredients(tester);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(find.text('Original recipe'), findsOneWidget);

    await tester.tap(find.text('Regenerate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(find.text('Could not generate this recipe: AI API HTTP 500'), findsOneWidget);
    // The failed regeneration left the existing recipe in place, and the
    // button is re-enabled rather than stuck showing its spinner. Shows
    // once in the picker tile's summary, once in the card.
    expect(find.text('Original recipe'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
            find.ancestor(of: find.text('Regenerate recipe'), matching: find.bySubtype<TextButton>()),
          )
          .onPressed,
      isNotNull,
    );
  });

  testWidgets(
    'prompts for the next model when a full-plan slot regeneration call is still rate limited, and continues with it',
    (tester) async {
      final repository = StoreConfigRepository();
      await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');
      await aiConfigRepo.saveModels(['model-a', 'model-b']);

      final mealPlanConfigRepository = MealPlanConfigRepository();
      await mealPlanConfigRepository.save(
        const MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
        ),
      );

      final scraper = _FakePagesScraper({
        'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      });
      final extraction = _FakeExtractionService({
        'IGA': () async => const [
          DealItem(
            name: 'Chicken thighs',
            price: '3.99\$',
            unit: 'lb',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: 1,
          ),
        ],
      });

      final previewService = _FakePreviewService(
        (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: mealSlots.single.mealType,
              protein: mealSlots.single.protein,
              count: mealSlots.single.count,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Big-batch chicken thigh stir-fry.',
            ),
          ],
        ),
      );

      final generationService = _FakeModelAwareGenerationService((model) async {
        if (model == 'model-a') throw RateLimitedException(model);
        return const MealPlanFull(
          slots: [
            MealSlotFull(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 5,
              portionsPerMeal: 3,
              proteinComponent: MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Roast chicken thighs',
                usesWeeklyDeal: false,
              ),
              carbComponent: MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
              vegetableComponent: MealComponent(
                type: MealComponentType.simpleSide,
                name: 'Broccoli',
                usesWeeklyDeal: false,
              ),
            ),
          ],
        );
      });

      var promptCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            scraperService: scraper,
            extractionService: extraction,
            aiConfigRepository: aiConfigRepo,
            mealPlanConfigRepository: mealPlanConfigRepository,
            previewService: previewService,
            generationService: generationService,
            rateLimitWait: Duration.zero,
            rateLimitPrompt: (context, {required currentModel, nextModel}) async {
              promptCalls++;
              return RateLimitChoice.nextModel;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Fetch deals'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Preview meal plan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Looks good, generate preview'));
      await tester.pumpAndSettle();
      await _confirmIngredients(tester);
      await tester.tap(find.text('Generate recipe'));
      await _confirmSuggestion(tester);
      await tester.pumpAndSettle();

      // Generating the initial recipe already used up one rate-limit
      // fallback (model-a -> model-b). Shows once in the picker tile's
      // summary, once in the card.
      expect(promptCalls, 1);
      expect(find.text('Roast chicken thighs'), findsOneWidget);

      await tester.tap(find.text('Regenerate recipe'));
      await _confirmSuggestion(tester);
      await tester.pumpAndSettle();

      // Regenerating this slot falls back through model-a -> model-b again,
      // independently of the initial generation call.
      expect(promptCalls, 2);
      expect(find.text('Roast chicken thighs'), findsOneWidget);
    },
  );

  testWidgets('shows an error snackbar and re-enables the button when the preview call fails', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService((mealSlots, portionsPerMeal, items) async {
      throw Exception('boom');
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    expect(find.text('Could not generate preview: boom'), findsOneWidget);
    // Stays on the structure step (not silently kicked back to the deals
    // view) so the user doesn't have to reopen and re-confirm it - the
    // button falls back to its initial label instead of getting stuck
    // showing "Generating…".
    expect(find.text('Looks good, generate preview'), findsOneWidget);
  });

  testWidgets('cancelling the anchor swap dialog leaves the anchor item unchanged', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Ground pork',
          price: '4.49\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    await tester.tap(_anchor(0, 'Chicken thighs'));
    await tester.pumpAndSettle();
    expect(find.text('Swap the protein'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(_anchor(0, 'Chicken thighs'), findsOneWidget);
  });

  testWidgets('prompts for the next model when the preview call is still rate limited, and continues with it', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    await aiConfigRepo.saveModels(['model-a', 'model-b']);

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakeModelAwarePreviewService((model) async {
      if (model == 'model-a') throw RateLimitedException(model);
      return MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: 3,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      );
    });

    String? promptedCurrent;
    String? promptedNext;
    var promptCalls = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          rateLimitWait: Duration.zero,
          rateLimitPrompt: (context, {required currentModel, nextModel}) async {
            promptCalls++;
            promptedCurrent = currentModel;
            promptedNext = nextModel;
            return RateLimitChoice.nextModel;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    expect(promptCalls, 1);
    expect(promptedCurrent, 'model-a');
    expect(promptedNext, 'model-b');
    expect(find.text('Lunch · meat'), findsOneWidget);
  });

  testWidgets('regenerates a single slot without affecting the other slots', (tester) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [
          MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5),
          MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 4),
        ],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Ground pork',
          price: '4.49\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Tofu',
          price: '2.29\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService((mealSlots, portionsPerMeal, items) async {
      if (mealSlots.length == 2) {
        return MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 5,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Original lunch note.',
            ),
            MealSlotPreview(
              mealType: MealType.supper,
              protein: 'tofu',
              count: 4,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Tofu', store: 'IGA')],
              note: 'Original supper note.',
            ),
          ],
        );
      }
      final slot = mealSlots.single;
      return MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: slot.mealType,
            protein: slot.protein,
            count: slot.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Ground pork', store: 'IGA')],
            note: 'Regenerated lunch note.',
          ),
        ],
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    // One meal at a time: lunch first, supper behind its picker tile.
    expect(find.text('Original lunch note.'), findsOneWidget);
    expect(find.text('Original supper note.'), findsNothing);
    expect(previewService.calls.length, 1);

    // Cancelling the dialog suggests nothing.
    await tester.tap(_inIngredientCard(0, find.text('Suggest others')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(previewService.calls.length, 1);

    await tester.tap(_inIngredientCard(0, find.text('Suggest others')));
    await _confirmSuggestion(tester, 'Make it vegetarian');
    await tester.pumpAndSettle();

    expect(previewService.calls.length, 2);
    expect(previewService.calls[1].length, 1);
    expect(previewService.calls[1].single.mealType, MealType.lunch);
    expect(previewService.previewRequests[1], 'Make it vegetarian');
    // The regenerate call is told the supper slot's current anchor, so the
    // AI doesn't reuse an ingredient another slot is already using.
    expect(previewService.usedAnchorsCalls[1].map((a) => a.name), ['Tofu']);
    // ...and the other slot itself, with its count, so plan-wide frequency
    // limits ("no more than 2 days of fish") still hold on a regenerate.
    expect(previewService.otherSlotsCalls[1].single.mealType, MealType.supper);
    expect(previewService.otherSlotsCalls[1].single.count, greaterThan(0));

    // The regenerated slot changed...
    expect(find.text('Regenerated lunch note.'), findsOneWidget);
    expect(_anchor(0, 'Ground pork'), findsOneWidget);
    expect(find.textContaining('Chicken thighs'), findsNothing);

    // ...and the supper meal is untouched.
    await tester.tap(find.byKey(const ValueKey('review-step-1')));
    await tester.pumpAndSettle();
    expect(find.text('Original supper note.'), findsOneWidget);
    expect(_anchor(1, 'Tofu'), findsOneWidget);
  });

  testWidgets('adds an anchor item to a slot via the Add item chip', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Ground pork',
          price: '4.49\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Ground pork'), findsNothing);

    await _tapVisible(tester, find.text('Add item'));
    expect(find.text('Add an item'), findsOneWidget);
    // Chicken thighs is already an anchor, so it should not be offered again.
    expect(find.widgetWithText(ListTile, 'Chicken thighs'), findsNothing);

    await tester.tap(find.text('Ground pork'));
    await tester.pumpAndSettle();

    // The picker tile's protein-summary row keeps showing Chicken thighs
    // (the first protein-category anchor), so its chip is checked by exact
    // text to avoid also matching the tile.
    // The added item goes on the "Also" row, next to the protein.
    expect(_anchor(0, 'Chicken thighs'), findsOneWidget);
    expect(
      find.descendant(of: find.byKey(const ValueKey('role-0-other')), matching: _anchor(0, 'Ground pork')),
      findsOneWidget,
    );

    // ✨ on an extra item asks for another ingredient; cancelling changes nothing.
    await _tapVisible(tester, find.descendant(of: _anchor(0, 'Ground pork'), matching: find.byTooltip('Suggest another')));
    expect(find.text('Suggest another ingredient'), findsOneWidget);
    expect(find.text('From the pantry'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(_anchor(0, 'Ground pork'), findsOneWidget);
  });

  testWidgets('removes an anchor item from a slot via its chip delete icon', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    expect(_anchor(0, 'Chicken thighs'), findsOneWidget);

    final deleteIcon = find.descendant(of: _anchor(0, 'Chicken thighs'), matching: find.byTooltip('Remove'));
    await tester.tap(deleteIcon);
    await tester.pumpAndSettle();

    // Removing the only protein leaves the row offering to choose one.
    expect(find.textContaining('Chicken thighs'), findsNothing);
    expect(find.text('Choose a protein'), findsOneWidget);

    // On the recipes step, the meal's tile falls back to its protein type.
    await _confirmIngredients(tester);
    expect(find.descendant(of: find.byKey(const ValueKey('review-step-0')), matching: find.text('meat')), findsOneWidget);
  });

  testWidgets('shows a spinner on the card while a slot regenerate call is pending', (tester) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakeDeferredPreviewService();

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();

    // Resolve the initial generate call (previewService.completers[0]) to
    // get the preview on screen before exercising the regenerate button
    // with its own, independently-controlled call.
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();
    previewService.completers[0].complete(
      MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: 3,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Lunch · meat'), findsOneWidget);

    final lunchCard = find.ancestor(of: find.text('Lunch · meat'), matching: find.byType(Card));
    final regenerateButton = find.descendant(of: lunchCard, matching: find.byIcon(Icons.refresh));
    await tester.tap(regenerateButton);
    await _confirmSuggestion(tester);
    await tester.pump();
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.descendant(of: lunchCard, matching: find.byType(CircularProgressIndicator)), findsOneWidget);
    expect(find.descendant(of: lunchCard, matching: find.byIcon(Icons.refresh)), findsNothing);

    previewService.completers[1].complete(
      MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: 3,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Regenerated note.',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Regenerated note.'), findsOneWidget);
    expect(find.descendant(of: lunchCard, matching: find.byIcon(Icons.refresh)), findsOneWidget);
  });

  testWidgets('shows a spinner on the card while the first recipe generation is pending', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );
    final generationService = _FakeDeferredGenerationService();

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    await _confirmIngredients(tester);
    expect(find.text('Generate recipe'), findsOneWidget);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pump();
    await tester.pump();

    // While pending: the Generate button is replaced by a spinner, labeled
    // with the in-flight phase reported via onPhase.
    expect(find.text('Generate recipe'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Searching for real recipe links…'), findsOneWidget);

    // Moving to the second (extraction) phase swaps the card's label, same
    // as the real service reporting onPhase('extraction') once research
    // hands off its notes to the structured-output call.
    generationService.onPhaseCallbacks.single?.call('extraction');
    await tester.pump();
    expect(find.text('Searching for real recipe links…'), findsNothing);
    expect(find.text('Writing out the recipe…'), findsOneWidget);

    generationService.completers.single.complete(
      MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: 3,
            proteinComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Chicken stir-fry',
              usesWeeklyDeal: false,
            ),
            carbComponent: const MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
            vegetableComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Broccoli',
              usesWeeklyDeal: false,
            ),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    // On the card; the picker tile shows the anchor kept on the protein.
    expect(find.text('Chicken stir-fry'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('shows an error snackbar when a slot regenerate call fails', (tester) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    var callCount = 0;
    final previewService = _FakePreviewService((mealSlots, portionsPerMeal, items) async {
      callCount++;
      if (callCount == 1) {
        return MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 5,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Big-batch chicken thigh stir-fry.',
            ),
          ],
        );
      }
      throw Exception('boom');
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Suggest others'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(find.text('Could not regenerate these suggestions: boom'), findsOneWidget);
    // The original slot is untouched and the button is usable again.
    expect(find.text('Big-batch chicken thigh stir-fry.'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
            find.ancestor(of: find.text('Suggest others'), matching: find.bySubtype<TextButton>()),
          )
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('cancelling the add-item dialog leaves the anchors unchanged', (tester) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Ground pork',
          price: '4.49\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    await _tapVisible(tester, find.text('Add item'));
    expect(find.text('Add an item'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Exact chip text - the picker tile above shows the same anchor's bare
    // name in its own protein-summary row.
    expect(_anchor(0, 'Chicken thighs'), findsOneWidget);
    expect(find.textContaining('Ground pork'), findsNothing);
  });

  testWidgets('prompts for the next model when a slot regenerate call is still rate limited, and continues with it', (
    tester,
  ) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    await aiConfigRepo.saveModels(['model-a', 'model-b']);

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    // Every previewMealPlan call (both the initial generate and the slot
    // regenerate) starts a fresh ModelFallbackController from model-a, so
    // this fake rate-limits and prompts on every call, not just the first.
    final previewService = _FakeModelAwarePreviewService((model) async {
      if (model == 'model-a') throw RateLimitedException(model);
      return MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: 3,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'note',
          ),
        ],
      );
    });

    var promptCalls = 0;
    String? promptedCurrent;
    String? promptedNext;

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          rateLimitWait: Duration.zero,
          rateLimitPrompt: (context, {required currentModel, nextModel}) async {
            promptCalls++;
            promptedCurrent = currentModel;
            promptedNext = nextModel;
            return RateLimitChoice.nextModel;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    expect(promptCalls, 1, reason: 'the initial generate call rate-limited once');

    final lunchCard = find.ancestor(of: find.text('Lunch · meat'), matching: find.byType(Card));
    final regenerateButton = find.descendant(of: lunchCard, matching: find.byIcon(Icons.refresh));
    await tester.tap(regenerateButton);
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(promptCalls, 2, reason: 'the regenerate call goes through its own rate-limit retry flow');
    expect(promptedCurrent, 'model-a');
    expect(promptedNext, 'model-b');

    // "Regenerate all suggestions" (the app bar action, not the per-card
    // one) is its own call site too, with its own rate-limit retry flow.
    await tester.tap(find.byTooltip('Regenerate all suggestions'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(promptCalls, 3, reason: 'regenerating every suggestion goes through its own rate-limit retry flow too');

    await tester.tap(find.descendant(of: _anchor(0, 'Chicken thighs'), matching: find.byTooltip('Suggest another')));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(promptCalls, 4, reason: 'suggesting another ingredient goes through its own rate-limit retry flow too');
    expect(_anchor(0, 'Ground pork'), findsOneWidget);
  });

  testWidgets("shows an error snackbar and re-enables the button when review's own regenerate-all call fails", (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    // Succeeds for the structure step's own initial generate call, then
    // fails for review's "regenerate all suggestions" - a distinct call
    // site from structure's, with its own error handling to exercise.
    var callCount = 0;
    final previewService = _FakePreviewService((mealSlots, portionsPerMeal, items) async {
      callCount++;
      if (callCount > 1) throw Exception('boom');
      return MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'note',
          ),
        ],
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Regenerate all suggestions'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    expect(find.text('Could not generate preview: boom'), findsOneWidget);
    final regenerateAllButton = tester.widget<IconButton>(
      find.ancestor(of: find.byTooltip('Regenerate all suggestions'), matching: find.byType(IconButton)),
    );
    expect(regenerateAllButton.onPressed, isNotNull);
  });

  testWidgets(
    'shows a reminder instead of doing nothing when regenerating all or editing structure with no API key set',
    (tester) async {
      final repository = StoreConfigRepository();
      final draftRepository = MealPlanDraftRepository();
      await draftRepository.save(
        const MealPlanDraft(
          config: MealPlanConfig(
            portionsPerMeal: 3,
            diversityWindowDays: 28,
            mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
          ),
          preview: MealPlanPreview(
            slots: [
              MealSlotPreview(
                mealType: MealType.lunch,
                protein: 'meat',
                count: 5,
                portionsPerMeal: 3,
                anchorItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
                note: 'Big-batch chicken thigh stir-fry.',
              ),
            ],
          ),
          slotRecipes: [null],
        ),
      );

      // No API key was ever configured this session - restoring the draft
      // is the only way review is reachable at all here.
      await tester.pumpWidget(
        MaterialApp(home: PlanifScreen(repository: repository, mealPlanDraftRepository: draftRepository)),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Continue planning'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Regenerate all suggestions'));
      await tester.pumpAndSettle();
      expect(find.text('Set your Google AI API key in Config first.'), findsOneWidget);

      await tester.tap(find.byTooltip('Edit meal plan structure'));
      await tester.pumpAndSettle();
      // Stays on review - never opened structure without a key to generate
      // with.
      expect(find.text('What to plan'), findsNothing);
      expect(find.text('Set your Google AI API key in Config first.'), findsOneWidget);
    },
  );

  testWidgets('does not offer an anchor already used by another slot in the swap or add picker', (tester) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [
          MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5),
          MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 4),
        ],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Ground pork',
          price: '4.49\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Tofu',
          price: '2.29\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Lunch note.',
          ),
          MealSlotPreview(
            mealType: MealType.supper,
            protein: 'tofu',
            count: 4,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Tofu', store: 'IGA')],
            note: 'Supper note.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    // Swap the supper slot's Tofu anchor: Chicken thighs is already used by
    // the lunch slot, so only Ground pork should be offered.
    await tester.tap(find.byKey(const ValueKey('review-step-1')));
    await tester.pumpAndSettle();
    await _tapVisible(tester, _anchor(1, 'Tofu'));
    expect(find.text('Swap the protein'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Chicken thighs'), findsNothing);
    expect(find.widgetWithText(ListTile, 'Ground pork'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Add an anchor to the lunch slot: Tofu is already used by the supper
    // slot, so only Ground pork should be offered there too.
    await tester.tap(find.byKey(const ValueKey('review-step-0')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(_inIngredientCard(0, find.text('Add item')));
    await tester.pumpAndSettle();
    await tester.tap(_inIngredientCard(0, find.text('Add item')));
    await tester.pumpAndSettle();
    expect(find.text('Add an item'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Tofu'), findsNothing);
    expect(find.widgetWithText(ListTile, 'Chicken thighs'), findsNothing, reason: 'already an anchor on this slot');
    expect(find.widgetWithText(ListTile, 'Ground pork'), findsOneWidget);
  });

  testWidgets('treats the same produce name at a different store as already used too', (tester) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [
      StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga'),
      StoreConfig(id: 'metro', name: 'Metro', flyerUrl: 'https://example.com/metro'),
    ]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [
          MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5),
          MealSlot(id: 'supper-meat', mealType: MealType.supper, protein: 'meat', count: 2),
        ],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      'metro': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(
          name: 'Brocoli',
          price: '1.99\$',
          unit: 'lb',
          category: DealCategory.vegetables,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(name: 'Rice', price: '2.99\$', unit: '', category: DealCategory.carbs, storeName: 'IGA', pageIndex: 1),
      ],
      'Metro': () async => const [
        DealItem(
          name: 'Brocoli',
          price: '2.49\$',
          unit: 'lb',
          category: DealCategory.vegetables,
          storeName: 'Metro',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Brocoli', store: 'IGA')],
            note: 'Lunch note.',
          ),
          MealSlotPreview(
            mealType: MealType.supper,
            protein: 'meat',
            count: 2,
            portionsPerMeal: portionsPerMeal,
            // Deliberately not a real deal item name, so it doesn't collide
            // with anything checked below.
            anchorItems: const [AnchorItem(name: 'Ground beef', store: 'Metro')],
            note: 'Supper note.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    // The lunch slot is anchored on IGA's Brocoli - Metro's Brocoli is the
    // same produce under a different store, so the add picker on the
    // supper slot must not offer it either.
    await tester.tap(find.byKey(const ValueKey('review-step-1')));
    await tester.pumpAndSettle();
    expect(find.text('Supper · meat'), findsOneWidget);
    await tester.ensureVisible(_inIngredientCard(1, find.text('Add item')));
    await tester.pumpAndSettle();
    await tester.tap(_inIngredientCard(1, find.text('Add item')));
    await tester.pumpAndSettle();

    expect(find.text('Add an item'), findsOneWidget);
    // Both listings of Brocoli (IGA and Metro) are excluded, since the lunch
    // slot already claims the ingredient regardless of which store it's
    // from - but unrelated items are still offered, proving the dialog
    // isn't just empty for an unrelated reason.
    expect(find.widgetWithText(ListTile, 'Brocoli'), findsNothing);
    expect(find.widgetWithText(ListTile, 'Chicken thighs'), findsOneWidget);
    expect(find.widgetWithText(ListTile, 'Rice'), findsOneWidget);
  });

  testWidgets('the structure step shows the current meal plan config before generating', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        dietaryNotes: 'No shellfish.',
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();

    // The saved config is shown, not yet sent to the AI - the CTA to
    // actually generate is what's on screen instead of a preview.
    expect(find.text('What to plan'), findsOneWidget);
    expect(find.widgetWithText(TextFormField, 'Portions per meal'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    expect(find.text('28'), findsOneWidget);
    expect(find.text('No shellfish.'), findsOneWidget);
    expect(find.byKey(const ValueKey('structure-protein-lunch-meat')), findsOneWidget);
    expect(find.text('5 meals / week'), findsOneWidget);
    expect(find.text('Looks good, generate preview'), findsOneWidget);
    expect(find.text('Lunch · meat'), findsNothing);
  });

  testWidgets('editing the structure step before confirming changes what is generated, without touching the saved default', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Note.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextFormField, 'Portions per meal'), '4');
    await tester.enterText(find.widgetWithText(TextFormField, 'Diversity window (days)'), '10');
    await tester.enterText(find.widgetWithText(TextFormField, 'Additional planning instructions'), 'No fish.');
    await tester.enterText(find.byKey(const ValueKey('structure-protein-lunch-meat')), 'chicken');
    await tester.enterText(find.byKey(const ValueKey('structure-count-lunch-meat')), '6');
    await tester.tap(find.byKey(const ValueKey('structure-meal-type-lunch-meat')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('supper').last);
    await tester.pumpAndSettle();

    // Edits aren't sent to the AI yet - still on the structure step.
    expect(previewService.calls, isEmpty);

    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    expect(previewService.calls.single.single.protein, 'chicken');
    expect(previewService.calls.single.single.count, 6);
    expect(previewService.calls.single.single.mealType, MealType.supper);
    expect(previewService.portionsPerMealCalls.single, 4);
    expect(previewService.dietaryNotesCalls.single, 'No fish.');
    expect(find.text('Supper · chicken'), findsOneWidget);

    // Confirming only applies to this week's flow - the saved default (what
    // Config screen and future weeks start from) is untouched unless the
    // user explicitly taps one of the "Save as default" buttons.
    final saved = await mealPlanConfigRepository.load();
    expect(saved.portionsPerMeal, 3);
    expect(saved.diversityWindowDays, 28);
    expect(saved.dietaryNotes, isEmpty);
    expect(saved.mealSlots.single.protein, 'meat');
    expect(saved.mealSlots.single.count, 5);
    expect(saved.mealSlots.single.mealType, MealType.lunch);
  });

  testWidgets('adding a meal slot on the structure step includes it in what is generated, without touching the saved default', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          for (final slot in mealSlots)
            MealSlotPreview(
              mealType: slot.mealType,
              protein: slot.protein,
              count: slot.count,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Note.',
            ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(TextFormField, 'Protein'), findsOneWidget);

    await tester.tap(find.byTooltip('Add meal slot'));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(TextFormField, 'Protein'), findsNWidgets(2));
    expect(find.text('6 meals / week'), findsOneWidget);

    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    expect(previewService.calls.single.length, 2);
    final saved = await mealPlanConfigRepository.load();
    expect(saved.mealSlots.length, 1);
  });

  testWidgets(
    'removing a meal slot on the structure step drops it, disables the last remaining slot delete, without touching the saved default',
    (tester) async {
      tester.view.physicalSize = const Size(800, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final repository = StoreConfigRepository();
      await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');

      final mealPlanConfigRepository = MealPlanConfigRepository();
      await mealPlanConfigRepository.save(
        const MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [
            MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5),
            MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 4),
          ],
        ),
      );

      final scraper = _FakePagesScraper({
        'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      });
      final extraction = _FakeExtractionService({
        'IGA': () async => const [
          DealItem(
            name: 'Chicken thighs',
            price: '3.99\$',
            unit: 'lb',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: 1,
          ),
        ],
      });

      final previewService = _FakePreviewService(
        (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: mealSlots.single.mealType,
              protein: mealSlots.single.protein,
              count: mealSlots.single.count,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Note.',
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            scraperService: scraper,
            extractionService: extraction,
            aiConfigRepository: aiConfigRepo,
            mealPlanConfigRepository: mealPlanConfigRepository,
            previewService: previewService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Fetch deals'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Preview meal plan'));
      await tester.pumpAndSettle();

      expect(find.widgetWithText(TextFormField, 'Protein'), findsNWidgets(2));

      await tester.tap(find.byTooltip('Remove meal slot').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();

      expect(find.widgetWithText(TextFormField, 'Protein'), findsOneWidget);
      expect(find.text('4 meals / week'), findsOneWidget);
      // The only remaining slot can't be removed - at least one slot must
      // stay configured, same rule as ConfigScreen's own editor.
      final removeButton = tester.widget<IconButton>(
        find.ancestor(of: find.byTooltip('Remove meal slot'), matching: find.byType(IconButton)),
      );
      expect(removeButton.onPressed, isNull);

      await tester.tap(find.text('Looks good, generate preview'));
      await tester.pumpAndSettle();

      expect(previewService.calls.single.single.protein, 'tofu');
      final saved = await mealPlanConfigRepository.load();
      expect(saved.mealSlots.length, 2);
    },
  );

  testWidgets(
    'reopening the structure step from the preview view seeds it with the confirmed config, and regenerating replaces the preview',
    (tester) async {
      tester.view.physicalSize = const Size(800, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final repository = StoreConfigRepository();
      await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');

      final mealPlanConfigRepository = MealPlanConfigRepository();
      await mealPlanConfigRepository.save(
        const MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
        ),
      );

      final scraper = _FakePagesScraper({
        'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      });
      final extraction = _FakeExtractionService({
        'IGA': () async => const [
          DealItem(
            name: 'Chicken thighs',
            price: '3.99\$',
            unit: 'lb',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: 1,
          ),
        ],
      });

      final previewService = _FakePreviewService(
        (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: mealSlots.single.mealType,
              protein: mealSlots.single.protein,
              count: mealSlots.single.count,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Note for ${mealSlots.single.protein}.',
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            scraperService: scraper,
            extractionService: extraction,
            aiConfigRepository: aiConfigRepo,
            mealPlanConfigRepository: mealPlanConfigRepository,
            previewService: previewService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Fetch deals'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Preview meal plan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Looks good, generate preview'));
      await tester.pumpAndSettle();

      expect(find.text('Lunch · meat'), findsOneWidget);
      expect(find.text('Note for meat.'), findsOneWidget);

      await tester.tap(find.byTooltip('Edit meal plan structure'));
      await tester.pumpAndSettle();

      // Seeded from the config the preview on screen was actually generated
      // from, not a fresh reload from the repository.
      expect(find.byKey(const ValueKey('structure-protein-lunch-meat')), findsOneWidget);
      final editable = tester.widget<EditableText>(
        find.descendant(
          of: find.byKey(const ValueKey('structure-protein-lunch-meat')),
          matching: find.byType(EditableText),
        ),
      );
      expect(editable.controller.text, 'meat');

      await tester.enterText(find.byKey(const ValueKey('structure-protein-lunch-meat')), 'turkey');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Looks good, generate preview'));
      await tester.pumpAndSettle();

      expect(previewService.calls.length, 2);
      expect(previewService.calls[1].single.protein, 'turkey');
      expect(find.text('Lunch · turkey'), findsOneWidget);
      expect(find.text('Note for turkey.'), findsOneWidget);
      expect(find.text('Lunch · meat'), findsNothing);
      expect(find.text('Note for meat.'), findsNothing);

      // Neither confirmation touched the saved default - it still starts
      // future weeks from what it always did.
      final saved = await mealPlanConfigRepository.load();
      expect(saved.mealSlots.single.protein, 'meat');
    },
  );

  testWidgets('each "Save as default" button on the structure step persists only its own section', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Note.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();

    // Bumping portions and saving just that section as default shouldn't
    // touch dietary notes or meal slots in the saved default.
    await tester.enterText(find.widgetWithText(TextFormField, 'Portions per meal'), '4');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Save as default').first);
    await tester.pumpAndSettle();

    expect(find.text('Saved portions & diversity window as the default for future weeks.'), findsOneWidget);
    var saved = await mealPlanConfigRepository.load();
    expect(saved.portionsPerMeal, 4);
    expect(saved.dietaryNotes, isEmpty);
    expect(saved.mealSlots.single.protein, 'meat');

    // A SnackBar's display timer isn't animation-driven, so pumpAndSettle
    // won't wait it out on its own - let it fully expire before triggering
    // another one, or the next showSnackBar call just queues behind it.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // Same for dietary notes.
    await tester.enterText(find.widgetWithText(TextFormField, 'Additional planning instructions'), 'No fish.');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Save as default').last);
    await tester.pumpAndSettle();

    expect(find.text('Saved planning instructions as the default for future weeks.'), findsOneWidget);
    saved = await mealPlanConfigRepository.load();
    expect(saved.dietaryNotes, 'No fish.');
    expect(saved.mealSlots.single.protein, 'meat');

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // Same for meal slots.
    await tester.enterText(find.byKey(const ValueKey('structure-protein-lunch-meat')), 'chicken');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Save meal slots as default'));
    await tester.pumpAndSettle();

    expect(find.text('Saved meal slots as the default for future weeks.'), findsOneWidget);
    saved = await mealPlanConfigRepository.load();
    expect(saved.mealSlots.single.protein, 'chicken');
    expect(saved.portionsPerMeal, 4);
    expect(saved.dietaryNotes, 'No fish.');
  });

  testWidgets(
    'saving two different sections as default in quick succession does not drop either update',
    (tester) async {
      tester.view.physicalSize = const Size(800, 3000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final repository = StoreConfigRepository();
      await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');

      final mealPlanConfigRepository = MealPlanConfigRepository();
      await mealPlanConfigRepository.save(
        const MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
        ),
      );

      final scraper = _FakePagesScraper({
        'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      });
      final extraction = _FakeExtractionService({
        'IGA': () async => const [
          DealItem(
            name: 'Chicken thighs',
            price: '3.99\$',
            unit: 'lb',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: 1,
          ),
        ],
      });

      final previewService = _FakePreviewService(
        (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: mealSlots.single.mealType,
              protein: mealSlots.single.protein,
              count: mealSlots.single.count,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Note.',
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            scraperService: scraper,
            extractionService: extraction,
            aiConfigRepository: aiConfigRepo,
            mealPlanConfigRepository: mealPlanConfigRepository,
            previewService: previewService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Fetch deals'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Preview meal plan'));
      await tester.pumpAndSettle();

      await tester.enterText(find.widgetWithText(TextFormField, 'Portions per meal'), '4');
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextFormField, 'Additional planning instructions'), 'No fish.');
      await tester.pumpAndSettle();

      // Tap both sections' "Save as default" buttons back-to-back, before
      // either's read-modify-write against the repository has a chance to
      // finish. Without serializing these calls, both would load() the same
      // pre-update saved config and each would write back only their own
      // section - whichever save() finished last would silently overwrite
      // the other's change.
      await tester.tap(find.widgetWithText(TextButton, 'Save as default').first);
      await tester.tap(find.widgetWithText(TextButton, 'Save as default').last);
      await tester.pumpAndSettle();

      final saved = await mealPlanConfigRepository.load();
      expect(saved.portionsPerMeal, 4);
      expect(saved.dietaryNotes, 'No fish.');
      expect(saved.mealSlots.single.protein, 'meat');
    },
  );

  testWidgets('shows an error snackbar when saving a section as default fails', (tester) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = _FailingSaveMealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Note.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextFormField, 'Portions per meal'), '4');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Save as default').first);
    await tester.pumpAndSettle();

    expect(find.text('Could not save as default: boom'), findsOneWidget);
  });

  testWidgets(
    'each of deals, structure and review is a real pushed screen - popping walks back one at a time to Home',
    (tester) async {
      final repository = StoreConfigRepository();
      await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');

      final mealPlanConfigRepository = MealPlanConfigRepository();
      await mealPlanConfigRepository.save(
        const MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 1)],
        ),
      );

      final scraper = _FakePagesScraper({
        'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
      });
      final extraction = _FakeExtractionService({
        'IGA': () async => const [
          DealItem(
            name: 'Chicken thighs',
            price: '3.99\$',
            unit: 'lb',
            category: DealCategory.protein,
            storeName: 'IGA',
            pageIndex: 1,
          ),
        ],
      });

      final previewService = _FakePreviewService(
        (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: mealSlots.single.mealType,
              protein: mealSlots.single.protein,
              count: mealSlots.single.count,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Note.',
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            scraperService: scraper,
            extractionService: extraction,
            aiConfigRepository: aiConfigRepo,
            mealPlanConfigRepository: mealPlanConfigRepository,
            previewService: previewService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Fetch deals'));
      await tester.pumpAndSettle();
      expect(find.byType(BackButton), findsOneWidget);

      // Opening structure - and backing out of it without confirming - lands
      // right back on deals, exactly as it was left, not all the way at
      // Home.
      await tester.tap(find.text('Preview meal plan'));
      await tester.pumpAndSettle();
      expect(find.text('What to plan'), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Chicken thighs'), findsOneWidget);
      expect(find.text('Preview meal plan'), findsOneWidget);

      // This time confirm through to review - three real pushes deep now.
      await tester.tap(find.text('Preview meal plan'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Looks good, generate preview'));
      await tester.pumpAndSettle();
      expect(find.text('Lunch · meat'), findsOneWidget);

      // From review, back lands on structure (not deals, and not Home) -
      // the screen actually one level up from here.
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('What to plan'), findsOneWidget);

      // From structure, back lands on deals.
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Chicken thighs'), findsOneWidget);

      // From deals, back finally lands on Home - and there's nothing left to
      // pop, so the back button itself is gone.
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(BackButton), findsNothing);
      expect(find.text('Continue planning'), findsOneWidget);
    },
  );

  testWidgets('the platform back gesture pops exactly one pushed screen, same as tapping the back arrow', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Poulet',
          price: '3.99\$',
          unit: '',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    expect(find.text('Poulet'), findsOneWidget);

    // Simulates the platform back gesture/button (a phone's back gesture, or
    // a PWA's browser back) rather than tapping the app bar's own arrow -
    // this is a real Navigator route now, so the platform pops it on its
    // own with no custom wiring needed.
    Navigator.of(tester.element(find.byType(PlanifDealsScreen))).maybePop();
    await tester.pumpAndSettle();

    expect(find.text('Poulet'), findsNothing);
    expect(find.text('Continue planning'), findsOneWidget);
  });

  testWidgets('offers to continue a saved draft straight into review, without needing to fetch or regenerate', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    final draftRepository = MealPlanDraftRepository();
    await draftRepository.save(
      const MealPlanDraft(
        config: MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
        ),
        preview: MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 5,
              portionsPerMeal: 3,
              anchorItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Big-batch chicken thigh stir-fry.',
            ),
          ],
        ),
        slotRecipes: [
          MealSlotFull(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 5,
            portionsPerMeal: 3,
            proteinComponent: MealComponent(
              type: MealComponentType.link,
              name: 'General Tao Chicken',
              usesWeeklyDeal: true,
              dealItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            ),
            carbComponent: MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
            vegetableComponent: MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Broccoli',
              usesWeeklyDeal: false,
            ),
          ),
        ],
        ingredientsConfirmed: true,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(repository: repository, mealPlanDraftRepository: draftRepository),
      ),
    );
    await tester.pumpAndSettle();

    // Home offers to continue instead of the bare "Fetch deals" prompt,
    // since there's a draft to resume - left on the recipes step.
    expect(find.text('Fetch deals'), findsNothing);
    expect(find.text('Continue planning'), findsOneWidget);
    expect(find.text('1 of 1 recipe ready'), findsOneWidget);

    await tester.tap(find.text('Continue planning'));
    await tester.pumpAndSettle();

    // Straight into review with the previously generated recipe already
    // on screen - no fetch or regeneration needed.
    expect(find.text('General Tao Chicken'), findsOneWidget);
    expect(find.text("Save this week's plan"), findsOneWidget);
  });

  testWidgets(
    'restoring a draft reloads the API key even when the deal cache is empty, so regenerate actually calls the AI',
    (tester) async {
      final repository = StoreConfigRepository();
      final draftRepository = MealPlanDraftRepository();
      await draftRepository.save(
        const MealPlanDraft(
          config: MealPlanConfig(
            portionsPerMeal: 3,
            diversityWindowDays: 28,
            mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
          ),
          preview: MealPlanPreview(
            slots: [
              MealSlotPreview(
                mealType: MealType.lunch,
                protein: 'meat',
                count: 5,
                portionsPerMeal: 3,
                anchorItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
                note: 'Big-batch chicken thigh stir-fry.',
              ),
            ],
          ),
          slotRecipes: [null],
        ),
      );

      // No deals were ever fetched/cached - _loadCachedItems' side effect
      // (the old-only way _apiKey got set) never runs, so restoring the
      // draft is the only thing that can make the key available here.
      final aiConfigRepo = AiConfigRepository();
      await aiConfigRepo.saveApiKey('sk-test');

      // Regenerate reloads the config from here (not from the draft) - kept
      // to the same single slot so the fake preview service below doesn't
      // have to handle more than one.
      final mealPlanConfigRepository = MealPlanConfigRepository();
      await mealPlanConfigRepository.save(
        const MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
        ),
      );

      final previewService = _FakePreviewService(
        (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: mealSlots.single.mealType,
              protein: mealSlots.single.protein,
              count: mealSlots.single.count,
              portionsPerMeal: portionsPerMeal,
              anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
              note: 'Regenerated note.',
            ),
          ],
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: PlanifScreen(
            repository: repository,
            aiConfigRepository: aiConfigRepo,
            mealPlanConfigRepository: mealPlanConfigRepository,
            mealPlanDraftRepository: draftRepository,
            previewService: previewService,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Continue planning'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Regenerate all suggestions'));
      await _confirmSuggestion(tester);
      await tester.pumpAndSettle();

      // A missing API key would have shown a snackbar instead of calling the
      // preview service - reaching the call proves the API key was actually
      // reloaded from the restored draft, not left null.
      expect(find.text('Set your Google AI API key in Config first.'), findsNothing);
      expect(previewService.calls, hasLength(1));
      expect(find.text('Regenerated note.'), findsOneWidget);
    },
  );

  testWidgets('autosaves the draft as the preview and recipe are generated, then clears it once the week is saved', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);

    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');

    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
      ),
    );

    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
      ],
    });

    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: mealSlots.single.mealType,
            protein: mealSlots.single.protein,
            count: mealSlots.single.count,
            portionsPerMeal: portionsPerMeal,
            anchorItems: const [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Big-batch chicken thigh stir-fry.',
          ),
        ],
      ),
    );

    final generationService = _FakeGenerationService(
      (slots, items) async => MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: slots.single.mealType,
            protein: slots.single.protein,
            count: slots.single.count,
            portionsPerMeal: slots.single.portionsPerMeal,
            proteinComponent: const MealComponent(
              type: MealComponentType.link,
              name: 'General Tao Chicken',
              usesWeeklyDeal: true,
              dealItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            ),
            carbComponent: const MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
            vegetableComponent: const MealComponent(
              type: MealComponentType.simpleSide,
              name: 'Broccoli',
              usesWeeklyDeal: false,
            ),
          ),
        ],
      ),
    );

    final mealHistoryRepository = MealHistoryRepository();
    final draftRepository = MealPlanDraftRepository();

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
          mealHistoryRepository: mealHistoryRepository,
          mealPlanDraftRepository: draftRepository,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(await draftRepository.load(), isNull);

    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    // Generating the preview alone already checkpointed it, with no
    // recipe yet for the one slot.
    final afterPreview = await draftRepository.load();
    expect(afterPreview, isNotNull);
    expect(afterPreview!.preview.slots.single.note, 'Big-batch chicken thigh stir-fry.');
    expect(afterPreview.slotRecipes, [null]);

    await _confirmIngredients(tester);
    await tester.tap(find.text('Generate recipe'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();

    // Generating the slot's recipe checkpoints it too.
    final afterRecipe = await draftRepository.load();
    expect(afterRecipe!.slotRecipes.single!.recipeName, 'General Tao Chicken');

    await tester.tap(find.text("Save this week's plan"));
    await tester.pumpAndSettle();

    // The plan is committed to history now - the draft has served its
    // purpose and is cleared so reopening won't resurface it.
    expect(await draftRepository.load(), isNull);
  });

  testWidgets('recipes keep every confirmed ingredient, may add a deal item, and can all be generated in one go', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);
    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 2,
        diversityWindowDays: 28,
        mealSlots: [
          MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 3),
          MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 2),
        ],
      ),
    );

    DealItem deal(String name, DealCategory category) =>
        DealItem(name: name, price: '1.99\$', unit: '', category: category, storeName: 'IGA', pageIndex: 2);
    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => [
        deal('Chicken thighs', DealCategory.protein),
        deal('Tofu', DealCategory.protein),
        deal('Brocoli', DealCategory.vegetables),
        deal('Carottes', DealCategory.vegetables),
      ],
    });
    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => const MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 3,
            portionsPerMeal: 2,
            anchorItems: [
              AnchorItem(name: 'Chicken thighs', store: 'IGA'),
              AnchorItem(name: 'Brocoli', store: 'IGA'),
            ],
            note: 'Chicken and broccoli.',
          ),
          MealSlotPreview(
            mealType: MealType.supper,
            protein: 'tofu',
            count: 2,
            portionsPerMeal: 2,
            anchorItems: [AnchorItem(name: 'Tofu', store: 'IGA')],
            note: 'Tofu bowl.',
          ),
        ],
      ),
    );
    MealComponent side(String name, [List<AnchorItem> dealItems = const []]) => MealComponent(
      type: MealComponentType.simpleSide,
      name: name,
      usesWeeklyDeal: dealItems.isNotEmpty,
      dealItems: dealItems,
    );
    final generationService = _FakeGenerationService((slots, items) async {
      final slot = slots.single;
      final isLunch = slot.mealType == MealType.lunch;
      return MealPlanFull(
        slots: [
          MealSlotFull(
            mealType: slot.mealType,
            protein: slot.protein,
            count: slot.count,
            portionsPerMeal: slot.portionsPerMeal,
            // Lunch's recipe forgets the confirmed Brocoli and picks up
            // Carottes from the deals instead.
            proteinComponent: side(isLunch ? 'Chicken roast' : 'Tofu bowl', [slot.anchorItems.first]),
            carbComponent: side('Rice'),
            vegetableComponent: isLunch
                ? side('Glazed carrots', const [AnchorItem(name: 'Carottes', store: 'IGA')])
                : side('Green salad'),
          ),
        ],
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
          generationService: generationService,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    // One meal at a time, through the same picker strip as the recipes step.
    expect(find.byKey(const ValueKey('ingredients-slot-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('ingredients-slot-1')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('review-step-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ingredients-slot-1')), findsOneWidget);

    // Swiping moves between meals too: right goes back to lunch, left to supper.
    await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ingredients-slot-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('ingredients-slot-1')), findsNothing);
    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ingredients-slot-1')), findsOneWidget);

    // Neither meal has a carb yet: both tiles are flagged, and confirming
    // names them and jumps back to the first one.
    expect(
      find.descendant(of: find.byKey(const ValueKey('review-step-0')), matching: find.byIcon(Icons.error_outline)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byKey(const ValueKey('review-step-1')), matching: find.byIcon(Icons.error_outline)),
      findsOneWidget,
    );
    await tester.tap(find.text('Confirm ingredients'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a carb for: Lunch · meat, Supper · tofu'), findsOneWidget);
    expect(find.byKey(const ValueKey('ingredients-slot-0')), findsOneWidget);
    expect(find.text('Recipes'), findsNothing);
    await _confirmIngredients(tester);

    await tester.tap(find.text('Generate all remaining recipes (2)'));
    await tester.pumpAndSettle();
    expect(generationService.otherMealsCalls.length, 2);
    // Supper was generated knowing lunch's recipe.
    expect(generationService.otherMealsCalls[1].single.recipeNames, isNotEmpty);
    expect(find.text("Save this week's plan"), findsOneWidget);

    // Generating all ends on the last meal; swipe back to lunch.
    await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text('Chicken roast'), findsOneWidget);
    // The lunch tile is the highlighted one again.
    final lunchTile = tester.widget<Container>(
      find.descendant(of: find.byKey(const ValueKey('review-step-0')), matching: find.byType(Container)).first,
    );
    expect((lunchTile.decoration! as BoxDecoration).color, isNotNull);
    // Brocoli was confirmed, so it stays on the meal even though the
    // recipe left it out; Carottes shows as added by the recipe.
    expect(find.text('Brocoli · IGA'), findsWidgets);
    expect(find.byKey(const ValueKey('added-deal-Carottes')), findsOneWidget);
    // A pantry carb has no store to show on its chip.
    expect(find.text('Quinoa'), findsWidgets);
    expect(find.text('Quinoa · Pantry'), findsNothing);
    expect(find.text("+ added by the recipe, from this week's deals"), findsOneWidget);

    // ...and the ingredient list's deals include both.
    await tester.tap(find.byTooltip('Extract ingredient list'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Brocoli'), findsWidgets);
    expect(find.textContaining('Carottes'), findsWidgets);
  });

  testWidgets('every meal needs a carb, from the pantry or the deals, before ingredients can be confirmed', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);
    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 2,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 3)],
      ),
    );
    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(
          name: 'Chicken thighs',
          price: '3.99\$',
          unit: 'lb',
          category: DealCategory.protein,
          storeName: 'IGA',
          pageIndex: 1,
        ),
        DealItem(name: 'Spaghetti', price: '1.49\$', unit: '', category: DealCategory.carbs, storeName: 'IGA', pageIndex: 2),
      ],
    });
    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => const MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 3,
            portionsPerMeal: 2,
            anchorItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA')],
            note: 'Chicken.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    // No carb yet, so confirming is refused, naming the meal.
    expect(find.text('Choose a carb'), findsOneWidget);
    await tester.tap(find.text('Confirm ingredients'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a carb for: Lunch · meat'), findsOneWidget);
    expect(find.text('Recipes'), findsNothing);

    // Something typed in counts as a pantry carb.
    await tester.tap(find.text('Choose a carb'));
    await tester.pumpAndSettle();
    expect(find.text('On sale this week'), findsOneWidget);
    expect(find.text('Spaghetti'), findsOneWidget);
    expect(find.text('Couscous'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Polenta');
    await tester.ensureVisible(find.text('Use'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use'));
    await tester.pumpAndSettle();
    expect(_anchor(0, 'Polenta'), findsOneWidget);
    expect(find.text('Pantry staple'), findsOneWidget);
    expect(find.text('Choose a carb'), findsNothing);

    // Tapping the carb reopens the carb picker; a deal carb replaces it.
    await tester.tap(_anchor(0, 'Polenta'));
    await tester.pumpAndSettle();
    expect(find.text('From the pantry'), findsOneWidget);
    await tester.tap(find.text('Spaghetti'));
    await tester.pumpAndSettle();
    expect(_anchor(0, 'Spaghetti'), findsOneWidget);
    expect(find.text('IGA · 1.49\$'), findsOneWidget);
    expect(find.textContaining('Polenta'), findsNothing);

    await _confirmIngredients(tester);
    expect(find.text('Recipes'), findsOneWidget);
    expect(find.text('Spaghetti · IGA'), findsOneWidget);
  });

  testWidgets('the carb row only holds the item marked as the carb, not whatever the flyer filed under Carbs', (
    tester,
  ) async {
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'maxi', name: 'Maxi', flyerUrl: 'https://example.com/maxi')]);
    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 4)],
      ),
    );
    final scraper = _FakePagesScraper({
      'maxi': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'Maxi': () async => const [
        // Misfiled by the flyer extraction: tofu is a protein, not a carb.
        DealItem(name: 'Tofu Unisoya', price: '4.99\$', unit: '', category: DealCategory.carbs, storeName: 'Maxi', pageIndex: 2),
        DealItem(name: 'Riz jasmin', price: '6.99\$', unit: '', category: DealCategory.carbs, storeName: 'Maxi', pageIndex: 3),
      ],
    });
    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => const MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.supper,
            protein: 'tofu',
            count: 4,
            portionsPerMeal: 3,
            anchorItems: [
              AnchorItem(name: 'Tofu Unisoya', store: 'Maxi'),
              AnchorItem(name: 'Riz jasmin', store: 'Maxi', role: AnchorRole.carb),
            ],
            note: 'Tofu stir-fry with jasmine rice.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    Finder inRow(String role, String name) =>
        find.descendant(of: find.byKey(ValueKey('role-0-$role')), matching: _anchor(0, name));

    expect(find.text('Choose a carb'), findsNothing);
    // Rice is on the Carb row; the misfiled tofu isn't.
    expect(inRow('carb', 'Riz jasmin'), findsOneWidget);
    expect(inRow('carb', 'Tofu Unisoya'), findsNothing);
    expect(_anchor(0, 'Tofu Unisoya'), findsOneWidget);
  });

  testWidgets('each item sits on the row for its part of the meal, and an empty row offers to choose one', (
    tester,
  ) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'maxi', name: 'Maxi', flyerUrl: 'https://example.com/maxi')]);
    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 3,
        diversityWindowDays: 28,
        mealSlots: [MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 4)],
      ),
    );
    final scraper = _FakePagesScraper({
      'maxi': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'Maxi': () async => const [
        // Misfiled by the flyer extraction: tofu is a protein, not a carb.
        DealItem(name: 'Tofu Unisoya', price: '4.99\$', unit: '', category: DealCategory.carbs, storeName: 'Maxi', pageIndex: 2),
        DealItem(name: 'Riz jasmin', price: '6.99\$', unit: '', category: DealCategory.carbs, storeName: 'Maxi', pageIndex: 3),
        DealItem(name: 'Brocoli', price: '2.49\$', unit: '', category: DealCategory.vegetables, storeName: 'Maxi', pageIndex: 4),
      ],
    });
    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => const MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.supper,
            protein: 'tofu',
            count: 4,
            portionsPerMeal: 3,
            anchorItems: [
              AnchorItem(name: 'Tofu Unisoya', store: 'Maxi', role: AnchorRole.protein),
              AnchorItem(name: 'Riz jasmin', store: 'Maxi', role: AnchorRole.carb),
            ],
            note: 'Tofu stir-fry with jasmine rice.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    Finder inRow(String role, String name) =>
        find.descendant(of: find.byKey(ValueKey('role-0-$role')), matching: _anchor(0, name));

    expect(inRow('protein', 'Tofu Unisoya'), findsOneWidget);
    expect(inRow('carb', 'Riz jasmin'), findsOneWidget);
    expect(find.text('Maxi · 6.99\$'), findsOneWidget);

    // No vegetable yet: its row offers one, opening the picker on vegetables.
    await _tapVisible(tester, find.text('Choose a vegetable'));
    expect(find.text('Choose a vegetable'), findsNWidgets(2));
    expect(find.widgetWithText(ListTile, 'Tofu Unisoya'), findsNothing);
    await tester.tap(find.widgetWithText(ListTile, 'Brocoli'));
    await tester.pumpAndSettle();
    expect(inRow('vegetable', 'Brocoli'), findsOneWidget);
    expect(find.text('Choose a vegetable'), findsNothing);

    // Tapping it opens the picker for a vegetable again.
    await tester.tap(find.descendant(of: _anchor(0, 'Brocoli'), matching: find.text('Brocoli')));
    await tester.pumpAndSettle();
    expect(find.text('Swap the vegetable'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(inRow('vegetable', 'Brocoli'), findsOneWidget);
  });

  testWidgets('one ingredient can be replaced by an AI suggestion or by an ingredient typed in, for any part of the meal', (
    tester,
  ) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);
    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 2,
        diversityWindowDays: 28,
        mealSlots: [
          MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 3),
          MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 2),
        ],
      ),
    );
    DealItem deal(String name, DealCategory category) =>
        DealItem(name: name, price: '2.99\$', unit: '', category: category, storeName: 'IGA', pageIndex: 2);
    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => [
        deal('Chicken thighs', DealCategory.protein),
        deal('Brocoli', DealCategory.vegetables),
        deal('Asperges', DealCategory.vegetables),
        deal('Tofu', DealCategory.protein),
      ],
    });
    var failNext = false;
    final suggestion = Completer<AnchorItem>();
    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => const MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 3,
            portionsPerMeal: 2,
            anchorItems: [
              AnchorItem(name: 'Chicken thighs', store: 'IGA', role: AnchorRole.protein),
              AnchorItem.pantry('Basmati rice'),
              AnchorItem(name: 'Brocoli', store: 'IGA', role: AnchorRole.vegetable),
            ],
            note: 'Chicken and broccoli.',
          ),
          MealSlotPreview(
            mealType: MealType.supper,
            protein: 'tofu',
            count: 2,
            portionsPerMeal: 2,
            anchorItems: [AnchorItem(name: 'Tofu', store: 'IGA', role: AnchorRole.protein), AnchorItem.pantry('Quinoa')],
            note: 'Tofu bowl.',
          ),
        ],
      ),
      replacementHandler: (replacing, role, alreadyUsed) {
        if (failNext) throw Exception('AI API HTTP 500');
        // Filling an empty row.
        if (replacing == null) return Future.value(AnchorItem.pantry('Kale', role: role));
        return suggestion.future;
      },
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    Finder inRow(int slot, String role, String name) =>
        find.descendant(of: find.byKey(ValueKey('role-$slot-$role')), matching: _anchor(slot, name));
    Finder suggestButton(int slot, String name) =>
        find.descendant(of: _anchor(slot, name), matching: find.byTooltip('Suggest another'));

    // ✨ on the vegetable asks for another vegetable, told what other meals use.
    await tester.tap(suggestButton(0, 'Brocoli'));
    await tester.pumpAndSettle();
    expect(find.text('Suggest another vegetable'), findsOneWidget);
    await _confirmSuggestion(tester, 'A green vegetable');
    await tester.pump();
    expect(previewService.replacementCalls.single?.name, 'Brocoli');
    // What was typed in the dialog goes with the request.
    expect(previewService.replacementRequests.single, 'A green vegetable');
    expect(find.descendant(of: _anchor(0, 'Brocoli'), matching: find.byType(CircularProgressIndicator)), findsOneWidget);
    // While it runs, nothing else on the ingredients can change, so the
    // answer can't land on a row filled meanwhile or repeat a fresh edit.
    expect(
      tester.widget<IconButton>(find.ancestor(of: suggestButton(0, 'Chicken thighs'), matching: find.byType(IconButton))).onPressed,
      isNull,
    );
    expect(tester.widget<InkWell>(_anchor(0, 'Chicken thighs')).onTap, isNull);
    expect(
      tester.widget<TextButton>(find.ancestor(of: find.text('Suggest others'), matching: find.bySubtype<TextButton>())).onPressed,
      isNull,
    );
    expect(
      tester.widget<TextButton>(find.ancestor(of: find.text('Add item'), matching: find.bySubtype<TextButton>())).onPressed,
      isNull,
    );
    suggestion.complete(const AnchorItem(name: 'Asperges', store: 'IGA', role: AnchorRole.vegetable));
    await tester.pumpAndSettle();
    expect(inRow(0, 'vegetable', 'Asperges'), findsOneWidget);
    expect(_anchor(0, 'Brocoli'), findsNothing);
    // Only that ingredient changed.
    expect(inRow(0, 'protein', 'Chicken thighs'), findsOneWidget);
    expect(inRow(0, 'carb', 'Basmati rice'), findsOneWidget);

    // A failed suggestion says so and leaves the ingredient as it was.
    failNext = true;
    await tester.tap(suggestButton(0, 'Chicken thighs'));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();
    expect(find.text('Could not suggest another: AI API HTTP 500'), findsOneWidget);
    expect(inRow(0, 'protein', 'Chicken thighs'), findsOneWidget);

    // Tapping the protein lets you type your own, not-on-sale protein.
    await tester.tap(find.descendant(of: _anchor(0, 'Chicken thighs'), matching: find.text('Chicken thighs')));
    await tester.pumpAndSettle();
    expect(find.text('Swap the protein'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Not on sale? Type an ingredient'), 'Chicken breast');
    await tester.tap(find.text('Use'));
    await tester.pumpAndSettle();
    expect(inRow(0, 'protein', 'Chicken breast'), findsOneWidget);
    expect(find.descendant(of: _anchor(0, 'Chicken breast'), matching: find.text('Not on sale')), findsOneWidget);
    expect(find.descendant(of: _anchor(0, 'Basmati rice'), matching: find.text('Pantry staple')), findsOneWidget);

    // The tofu meal has no vegetable: ✨ on its empty row suggests one and adds it.
    failNext = false;
    await tester.tap(find.byKey(const ValueKey('review-step-1')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byKey(const ValueKey('role-1-vegetable')), matching: find.text('Choose a vegetable')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('suggest-1-vegetable')));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();
    expect(previewService.replacementCalls.last, isNull);
    expect(inRow(1, 'vegetable', 'Kale'), findsOneWidget);
    expect(find.byKey(const ValueKey('suggest-1-vegetable')), findsNothing);
    expect(inRow(1, 'protein', 'Tofu'), findsOneWidget);
  });

  testWidgets('swaps an ingredient with the same part of another meal, or moves it to a meal without one', (
    tester,
  ) async {
    _useTallView(tester);
    final draftRepository = MealPlanDraftRepository();
    const lunchRecipe = MealSlotFull(
      mealType: MealType.lunch,
      protein: 'meat',
      count: 3,
      portionsPerMeal: 2,
      proteinComponent: MealComponent(type: MealComponentType.simpleSide, name: 'Chicken', usesWeeklyDeal: true),
      carbComponent: MealComponent(type: MealComponentType.simpleSide, name: 'Rice', usesWeeklyDeal: false),
      vegetableComponent: MealComponent(type: MealComponentType.simpleSide, name: 'Broccoli', usesWeeklyDeal: true),
    );
    await draftRepository.save(
      const MealPlanDraft(
        config: MealPlanConfig(
          portionsPerMeal: 2,
          diversityWindowDays: 28,
          mealSlots: [
            MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 3),
            MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 2),
            MealSlot(id: 'supper-fish', mealType: MealType.supper, protein: 'fish', count: 2),
          ],
        ),
        preview: MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 3,
              portionsPerMeal: 2,
              anchorItems: [
                AnchorItem(name: 'Chicken thighs', store: 'IGA', role: AnchorRole.protein),
                AnchorItem.pantry('Basmati rice'),
                AnchorItem(name: 'Brocoli', store: 'IGA', role: AnchorRole.vegetable),
                AnchorItem.pantry('Persil', role: AnchorRole.other),
                AnchorItem.pantry('Pois chiches', role: AnchorRole.other),
              ],
              note: 'Chicken and broccoli.',
            ),
            MealSlotPreview(
              mealType: MealType.supper,
              protein: 'tofu',
              count: 2,
              portionsPerMeal: 2,
              anchorItems: [
                AnchorItem(name: 'Tofu', store: 'IGA', role: AnchorRole.protein),
                AnchorItem.pantry('Pois chiches', role: AnchorRole.protein),
                AnchorItem.pantry('Quinoa'),
                AnchorItem(name: 'Carottes', store: 'IGA', role: AnchorRole.vegetable),
              ],
              note: 'Tofu bowl.',
            ),
            MealSlotPreview(
              mealType: MealType.supper,
              protein: 'fish',
              count: 2,
              portionsPerMeal: 2,
              anchorItems: [
                AnchorItem(name: 'Saumon', store: 'IGA', role: AnchorRole.protein),
                AnchorItem.pantry('Pois chiches', role: AnchorRole.protein),
                AnchorItem.pantry('Couscous'),
              ],
              note: 'Salmon.',
            ),
          ],
        ),
        slotRecipes: [lunchRecipe, lunchRecipe, null],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(repository: StoreConfigRepository(), mealPlanDraftRepository: draftRepository),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue planning'));
    await tester.pumpAndSettle();

    Finder inRow(int slot, String role, String name) =>
        find.descendant(of: find.byKey(ValueKey('role-$slot-$role')), matching: _anchor(slot, name));
    Finder swapButton(int slot, String name) =>
        find.descendant(of: _anchor(slot, name), matching: find.byTooltip('Swap with another meal'));

    // Proteins trade with any meal's protein, whatever its type - except one
    // this meal already has.
    await _tapVisible(tester, swapButton(0, 'Chicken thighs'));
    // Lunch's recipe is ready too: each choice says which recipes it discards.
    expect(find.text('Trade for Tofu - discards both recipes'), findsOneWidget);
    expect(find.text("Trade for Saumon - discards this meal's recipe"), findsOneWidget);
    expect(find.text('Trade for Pois chiches'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Every other meal already has chickpeas, so there's nowhere to swap them.
    await _tapVisible(tester, swapButton(0, 'Pois chiches'));
    expect(find.text('No other meal to swap Pois chiches with.'), findsOneWidget);
    expect(find.text('Swap Pois chiches with another meal'), findsNothing);

    // An extra item can move to either supper, which have no extras.
    await _tapVisible(tester, swapButton(0, 'Persil'));
    expect(find.text('No extra item - moves Persil there - discards both recipes'), findsOneWidget);
    expect(find.text("No extra item - moves Persil there - discards this meal's recipe"), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    // Lunch's vegetable: trade it for the tofu supper's, or move it to the
    // fish supper, which has none.
    await tester.tap(swapButton(0, 'Brocoli'));
    await tester.pumpAndSettle();
    expect(find.text('Swap Brocoli with another meal'), findsOneWidget);
    // Each meal is named with its current protein.
    expect(find.text('Supper · tofu (Tofu)'), findsOneWidget);
    expect(find.text('Supper · fish (Saumon)'), findsOneWidget);
    expect(find.text('Trade for Carottes - discards both recipes'), findsOneWidget);
    expect(find.text("No vegetable - moves Brocoli there - discards this meal's recipe"), findsOneWidget);

    // Cancel changes nothing.
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(inRow(0, 'vegetable', 'Brocoli'), findsOneWidget);

    await tester.tap(swapButton(0, 'Brocoli'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Trade for Carottes - discards both recipes'));
    await tester.pumpAndSettle();
    expect(find.text('Swapped Brocoli with Carottes from Supper · tofu (Tofu).'), findsOneWidget);
    // A meal's note is about its protein and carb, so a vegetable swap keeps it.
    expect(find.text('Chicken and broccoli.'), findsOneWidget);
    expect(inRow(0, 'vegetable', 'Carottes'), findsOneWidget);
    expect(_anchor(0, 'Brocoli'), findsNothing);
    // Lunch's recipe no longer matches its ingredients.
    expect(find.text('Recipe ready - changing these items discards it.'), findsNothing);

    var draft = await draftRepository.load();
    expect(draft!.preview.slots[0].anchorItems.map((a) => a.name), ['Chicken thighs', 'Basmati rice', 'Carottes', 'Persil', 'Pois chiches']);
    expect(draft.preview.slots[1].anchorItems.map((a) => a.name), ['Tofu', 'Pois chiches', 'Quinoa', 'Brocoli']);
    expect(draft.slotRecipes, [null, null, null]);
    expect(draft.preview.slots.map((s) => s.note), ['Chicken and broccoli.', 'Tofu bowl.', 'Salmon.']);

    // Carbs only trade, keeping one carb per meal - never move to a meal
    // without one.
    await tester.tap(swapButton(0, 'Basmati rice'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Trade for Couscous'));
    await tester.pumpAndSettle();
    expect(inRow(0, 'carb', 'Couscous'), findsOneWidget);
    // A carb swap changes both meals, so their notes are cleared.
    expect(find.text('Chicken and broccoli.'), findsNothing);

    // Moving to a meal with no vegetable adds it there and leaves this row empty.
    await tester.tap(swapButton(0, 'Carottes'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('No vegetable - moves Carottes there'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byKey(const ValueKey('role-0-vegetable')), matching: find.text('Choose a vegetable')),
      findsOneWidget,
    );

    draft = await draftRepository.load();
    expect(draft!.preview.slots.map((s) => s.note), ['', 'Tofu bowl.', '']);
    expect(draft.preview.slots[0].anchorItems.map((a) => a.name), ['Chicken thighs', 'Couscous', 'Persil', 'Pois chiches']);
    expect(draft.preview.slots[2].anchorItems.map((a) => a.name), ['Saumon', 'Pois chiches', 'Basmati rice', 'Carottes']);
    expect(draft.preview.slots[2].anchorItems.last.role, AnchorRole.vegetable);

    // Trading the lunch's chicken for the fish supper's salmon.
    tester.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger)).clearSnackBars();
    await tester.pumpAndSettle();
    await _tapVisible(tester, swapButton(0, 'Chicken thighs'));
    await tester.tap(find.text('Trade for Saumon'));
    await tester.pumpAndSettle();
    expect(inRow(0, 'protein', 'Saumon'), findsOneWidget);
    // The supper is named as it is after the swap.
    expect(find.text('Swapped Chicken thighs with Saumon from Supper · fish (Chicken thighs).'), findsOneWidget);
    draft = await draftRepository.load();
    expect(draft!.preview.slots[0].anchorItems.map((a) => a.name), ['Saumon', 'Couscous', 'Persil', 'Pois chiches']);
    expect(draft.preview.slots[2].anchorItems.map((a) => a.name), ['Chicken thighs', 'Pois chiches', 'Basmati rice', 'Carottes']);
    // Salmon is now lunch's only protein, so lunch is labelled fish. The
    // supper still has its chickpeas, so it keeps its own label.
    expect(find.text('Lunch · fish'), findsOneWidget);
    expect(draft.preview.slots.map((s) => s.protein), ['fish', 'tofu', 'fish']);
    // Only this week's plan changes, never the saved structure.
    expect(draft.config.mealSlots.map((s) => s.protein), ['meat', 'tofu', 'fish']);
    expect(draft.preview.slots.map((s) => s.count), [3, 2, 2]);
  });

  testWidgets('a carb only trades, a meal\'s label follows its only protein, and a stale swap does nothing', (
    tester,
  ) async {
    _useTallView(tester);
    final draftRepository = MealPlanDraftRepository();
    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: mealSlots.single.protein,
            count: 3,
            portionsPerMeal: 2,
            anchorItems: const [AnchorItem(name: 'Lentilles', store: 'IGA', role: AnchorRole.protein)],
            note: 'Lentil stew.',
          ),
        ],
      ),
    );
    await draftRepository.save(
      const MealPlanDraft(
        config: MealPlanConfig(
          portionsPerMeal: 2,
          diversityWindowDays: 28,
          mealSlots: [
            MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 3),
            MealSlot(id: 'supper-tofu', mealType: MealType.supper, protein: 'tofu', count: 2),
            MealSlot(id: 'supper-fish', mealType: MealType.supper, protein: 'fish', count: 2),
          ],
        ),
        preview: MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 3,
              portionsPerMeal: 2,
              anchorItems: [
                AnchorItem(name: 'Chicken thighs', store: 'IGA', role: AnchorRole.protein),
                AnchorItem.pantry('Basmati rice'),
                AnchorItem(name: 'Brocoli', store: 'IGA', role: AnchorRole.vegetable),
              ],
              note: 'Chicken and broccoli.',
            ),
            MealSlotPreview(
              mealType: MealType.supper,
              protein: 'tofu',
              count: 2,
              portionsPerMeal: 2,
              anchorItems: [
                AnchorItem(name: 'Tofu', store: 'IGA', role: AnchorRole.protein),
                AnchorItem.pantry('Pois chiches', role: AnchorRole.protein),
                AnchorItem(name: 'Carottes', store: 'IGA', role: AnchorRole.vegetable),
              ],
              note: 'Tofu bowl.',
            ),
            MealSlotPreview(
              mealType: MealType.supper,
              protein: 'fish',
              count: 2,
              portionsPerMeal: 2,
              anchorItems: [],
              note: 'Fish.',
            ),
          ],
        ),
        slotRecipes: [null, null, null],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: StoreConfigRepository(),
          mealPlanDraftRepository: draftRepository,
          aiConfigRepository: aiConfigRepo,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue planning'));
    await tester.pumpAndSettle();

    Future<void> clearSnackBars() async {
      tester.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger)).clearSnackBars();
      await tester.pumpAndSettle();
    }

    Finder swapButton(String name) =>
        find.descendant(of: _anchor(0, name), matching: find.byTooltip('Swap with another meal'));

    // The supper has no carb: moving lunch's there would leave lunch without
    // one, so there's nothing to swap it with.
    await _tapVisible(tester, swapButton('Basmati rice'));
    expect(find.text('No other meal has a carb to trade Basmati rice for.'), findsOneWidget);
    expect(find.text('Swap Basmati rice with another meal'), findsNothing);
    await clearSnackBars();

    // The vegetable is removed while the dialog is open: picking a target
    // then swaps nothing and says so.
    await _tapVisible(tester, swapButton('Brocoli'));
    final remove = find.descendant(of: _anchor(0, 'Brocoli'), matching: find.byTooltip('Remove'));
    tester.widget<IconButton>(find.ancestor(of: remove, matching: find.byType(IconButton)).first).onPressed!();
    await tester.pump();
    await tester.tap(find.text('Trade for Carottes'));
    await tester.pumpAndSettle();
    expect(find.text('The meals changed meanwhile - nothing was swapped. Try again.'), findsOneWidget);
    var draft = await draftRepository.load();
    expect(draft!.preview.slots[1].anchorItems.map((a) => a.name), ['Tofu', 'Pois chiches', 'Carottes']);
    expect(draft.preview.slots[0].anchorItems.map((a) => a.name), ['Chicken thighs', 'Basmati rice']);
    await clearSnackBars();

    // Trading the chicken for one of the tofu supper's two proteins: lunch's
    // only protein is now chickpeas, so it takes the supper's label; the
    // supper still has its tofu, so it keeps its own.
    await _tapVisible(tester, swapButton('Chicken thighs'));
    expect(find.text('No protein - moves Chicken thighs there'), findsOneWidget);
    await tester.tap(find.text('Trade for Pois chiches'));
    await tester.pumpAndSettle();
    expect(find.text('Swapped Chicken thighs with Pois chiches from Supper · tofu (Tofu).'), findsOneWidget);
    await clearSnackBars();
    draft = await draftRepository.load();
    expect(draft!.preview.slots.map((s) => s.protein), ['tofu', 'tofu', 'fish']);

    // Moving the chickpeas to the fish supper, which has no protein: it takes
    // lunch's label. Lunch, left with no protein, keeps its own until one is
    // picked.
    await _tapVisible(tester, swapButton('Pois chiches'));
    await tester.tap(find.text('No protein - moves Pois chiches there'));
    await tester.pumpAndSettle();
    expect(find.text('Moved Pois chiches to Supper · tofu (Pois chiches).'), findsOneWidget);
    await clearSnackBars();
    draft = await draftRepository.load();
    expect(draft!.preview.slots.map((s) => s.protein), ['tofu', 'tofu', 'tofu']);
    // The saved structure never changes.
    expect(draft.config.mealSlots.map((s) => s.protein), ['meat', 'tofu', 'fish']);

    // "Suggest others" asks for the meal as it's labelled now.
    await tester.tap(_inIngredientCard(0, find.text('Suggest others')));
    await _confirmSuggestion(tester);
    await tester.pumpAndSettle();
    // (The fake answers with the label it was asked for.)
    expect(_anchor(0, 'Lentilles'), findsOneWidget);
    draft = await draftRepository.load();
    expect(draft!.preview.slots[0].protein, 'tofu');
  });

  testWidgets('suggesting another ingredient without an API key asks for one instead of calling the AI', (tester) async {
    final draftRepository = MealPlanDraftRepository();
    await draftRepository.save(
      const MealPlanDraft(
        config: MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
        ),
        preview: MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 5,
              portionsPerMeal: 3,
              anchorItems: [AnchorItem(name: 'Chicken thighs', store: 'IGA', role: AnchorRole.protein)],
              note: 'Chicken.',
            ),
          ],
        ),
        slotRecipes: [null],
      ),
    );
    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => throw Exception('not called'),
      replacementHandler: (replacing, role, alreadyUsed) async => throw Exception('not called'),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: StoreConfigRepository(),
          mealPlanDraftRepository: draftRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue planning'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Suggest another'));
    await tester.pumpAndSettle();
    expect(find.text('Set your Google AI API key in Config first.'), findsOneWidget);
    expect(previewService.replacementCalls, isEmpty);
    expect(_anchor(0, 'Chicken thighs'), findsOneWidget);
  });

  testWidgets('warns when two meals use the same kind of ingredient, e.g. two rices or two chicken cuts', (tester) async {
    _useTallView(tester);
    final repository = StoreConfigRepository();
    await repository.save(const [StoreConfig(id: 'iga', name: 'IGA', flyerUrl: 'https://example.com/iga')]);
    final aiConfigRepo = AiConfigRepository();
    await aiConfigRepo.saveApiKey('sk-test');
    final mealPlanConfigRepository = MealPlanConfigRepository();
    await mealPlanConfigRepository.save(
      const MealPlanConfig(
        portionsPerMeal: 2,
        diversityWindowDays: 28,
        mealSlots: [
          MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 3),
          MealSlot(id: 'supper-meat', mealType: MealType.supper, protein: 'meat', count: 2),
        ],
      ),
    );
    final scraper = _FakePagesScraper({
      'iga': const [FlyerPage(pageNumber: 1, altText: 'x')],
    });
    final extraction = _FakeExtractionService({
      'IGA': () async => const [
        DealItem(name: 'Hauts de cuisse de poulet', price: '3.99\$', unit: 'lb', category: DealCategory.protein, storeName: 'IGA', pageIndex: 1),
        DealItem(name: 'Poitrines de poulet', price: '5.99\$', unit: 'lb', category: DealCategory.protein, storeName: 'IGA', pageIndex: 1),
        DealItem(name: 'Riz Jasmin Dainty', price: '6.99\$', unit: '', category: DealCategory.carbs, storeName: 'IGA', pageIndex: 2),
        DealItem(name: 'Brocoli', price: '2.49\$', unit: '', category: DealCategory.vegetables, storeName: 'IGA', pageIndex: 3),
      ],
    });
    final previewService = _FakePreviewService(
      (mealSlots, portionsPerMeal, items) async => const MealPlanPreview(
        slots: [
          MealSlotPreview(
            mealType: MealType.lunch,
            protein: 'meat',
            count: 3,
            portionsPerMeal: 2,
            anchorItems: [
              AnchorItem(name: 'Hauts de cuisse de poulet', store: 'IGA', role: AnchorRole.protein),
              AnchorItem(name: 'Riz Jasmin Dainty', store: 'IGA', role: AnchorRole.carb),
            ],
            note: 'Chicken and rice.',
          ),
          MealSlotPreview(
            mealType: MealType.supper,
            protein: 'meat',
            count: 2,
            portionsPerMeal: 2,
            anchorItems: [
              AnchorItem(name: 'Poitrines de poulet', store: 'IGA', role: AnchorRole.protein),
              AnchorItem.pantry('Basmati rice'),
              AnchorItem(name: 'Brocoli', store: 'IGA', role: AnchorRole.vegetable),
            ],
            note: 'Chicken breast and rice.',
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(
          repository: repository,
          scraperService: scraper,
          extractionService: extraction,
          aiConfigRepository: aiConfigRepo,
          mealPlanConfigRepository: mealPlanConfigRepository,
          previewService: previewService,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fetch deals'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Preview meal plan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Looks good, generate preview'));
    await tester.pumpAndSettle();

    Finder repeat(int slot, String name) => find.byKey(ValueKey('repeat-$slot-$name'));
    Finder tileRepeatIcon(int slot) =>
        find.descendant(of: find.byKey(ValueKey('review-step-$slot')), matching: find.byIcon(Icons.repeat));

    // Lunch: both its chicken and its rice repeat in supper, under other names.
    expect(find.descendant(of: repeat(0, 'Hauts de cuisse de poulet'), matching: find.text('Also in Supper · meat')), findsOneWidget);
    expect(find.descendant(of: repeat(0, 'Riz Jasmin Dainty'), matching: find.text('Also in Supper · meat')), findsOneWidget);
    expect(tileRepeatIcon(0), findsOneWidget);
    expect(tileRepeatIcon(1), findsOneWidget);

    // Supper too - but not its broccoli, which only it uses.
    await tester.tap(find.byKey(const ValueKey('review-step-1')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: repeat(1, 'Basmati rice'), matching: find.text('Also in Lunch · meat')), findsOneWidget);
    expect(repeat(1, 'Poitrines de poulet'), findsOneWidget);
    expect(repeat(1, 'Brocoli'), findsNothing);

    // Changing supper's carb to quinoa clears the rice warning on both meals.
    await tester.tap(find.descendant(of: _anchor(1, 'Basmati rice'), matching: find.text('Basmati rice')));
    await tester.pumpAndSettle();
    // Every rice is marked as already used, not just the same name.
    expect(
      find.descendant(of: find.widgetWithText(ActionChip, 'Jasmine rice'), matching: find.byIcon(Icons.repeat)),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(ActionChip, 'Quinoa'));
    await tester.pumpAndSettle();
    expect(repeat(1, 'Quinoa'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('review-step-0')));
    await tester.pumpAndSettle();
    expect(repeat(0, 'Riz Jasmin Dainty'), findsNothing);
    // The chicken still repeats.
    expect(repeat(0, 'Hauts de cuisse de poulet'), findsOneWidget);
    expect(tileRepeatIcon(0), findsOneWidget);
  });

  testWidgets('a meal never ends up with the same ingredient twice, and copes with one that already has', (tester) async {
    _useTallView(tester);
    final draftRepository = MealPlanDraftRepository();
    await draftRepository.save(
      const MealPlanDraft(
        config: MealPlanConfig(
          portionsPerMeal: 3,
          diversityWindowDays: 28,
          mealSlots: [MealSlot(id: 'lunch-meat', mealType: MealType.lunch, protein: 'meat', count: 5)],
        ),
        preview: MealPlanPreview(
          slots: [
            MealSlotPreview(
              mealType: MealType.lunch,
              protein: 'meat',
              count: 5,
              portionsPerMeal: 3,
              // Two items with the same name, as an older plan or the AI
              // could have produced.
              anchorItems: [
                AnchorItem(name: 'Chicken thighs', store: 'IGA', role: AnchorRole.protein),
                AnchorItem.pantry('Rice'),
                AnchorItem.pantry('Parmesan', role: AnchorRole.other),
                AnchorItem.pantry('Parmesan', role: AnchorRole.other),
              ],
              note: 'Chicken.',
            ),
          ],
        ),
        slotRecipes: [null],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: PlanifScreen(repository: StoreConfigRepository(), mealPlanDraftRepository: draftRepository),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue planning'));
    await tester.pumpAndSettle();

    // Both show, without a duplicate-key error.
    expect(tester.takeException(), isNull);
    expect(find.text('Parmesan'), findsNWidgets(2));

    // Typing an ingredient the meal already has is refused.
    await tester.tap(find.text('Add item'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Not on sale? Type an ingredient'), 'chicken thighs');
    await tester.tap(find.text('Use'));
    await tester.pumpAndSettle();
    expect(find.text('chicken thighs is already in this meal.'), findsOneWidget);
    expect(find.textContaining('hicken thighs'), findsNWidgets(3), reason: 'the row, the meal tile and the snackbar only');
  });
}
