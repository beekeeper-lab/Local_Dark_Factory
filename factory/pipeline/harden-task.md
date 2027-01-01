Every other task of this bean is done and its tests pass. Assume it is still wrong
somewhere, and find out where. You did not write this code: read it as a stranger.

1. Read the bean (`factory/beans/<bean id>-*/bean.yaml`), then the source and tests
   this bean added or changed. The commits before you are not visible, so use the
   spec's file list.
2. Read each acceptance criterion word by word. Where its test checks less than the words
   say, check the words: "installed" means a real install would work, "every" means every.
   Then, for each criterion, write down inputs its existing test does not try,
   then run them. Work through at least:
   - the same thing given twice, in reverse order, or empty; ids that repeat; one
     name listed twice in a group
   - people or things that should not count: absent, removed, disabled, unknown ids
   - values of the wrong kind that Python accepts quietly: `True` for 1, `"no"` for a
     bool, NaN, infinity, negative numbers, a string where an enum is expected
     Test these at runtime, on every field. "The type checker catches it" is not an answer:
     data from a file or a request is never type checked. Accepted and then misjudged is
     a defect; so is a bool result that is not a bool
   - three or more items where the test uses two, and a realistic large size
   - a failure half way through, a timeout, and two callers at once
     Where the code has a time limit, build an event big enough to hit it (hundreds of
     items, thousands of rules). Is the answer still true, and the same on a second run?
   - an argument that is accepted and then ignored. List every field of each input type
     this code reads; for each field it never looks at (`enabled`, a group beside a list),
     set that field and see whether the answer should have changed
   - two inputs that overlap in part, where the test uses two that are equal
   - what the code REPORTS: does it blame the right thing, all of it, and nothing else?
     Does it claim success for something it never checked, such as a rule that applies to
     nobody? "Nothing to check" is not "passed"
3. For every input that gives a wrong answer, add a test that fails, run it and see it
   fail, then fix the code and see it pass. A defect in code from an earlier bean that
   you may not write to goes in your final message instead.
4. Try each new test against a deliberate break of the line it protects, then undo the
   break. A test that stays green proves nothing: rewrite it.

Stay inside what the bean asks for. Do not add features, refactor, rename anything
public, or weaken an existing test. Keep new tests few and pointed: the diff has a
size budget. Put them in the existing test files for this area.

Before you finish, reread what you were going to report as "accepted, not changed". A
value that has no sensible meaning for its field (an infinite distance, a string where a
list belongs) is a defect if the code stores it: refuse it, with a test.

The same goes for a choice the spec declared in its open questions. The bean outranks the
spec: if that choice makes an impossible case pass, or a good case fail, it is a defect. So is
input this code receives and then misreports, even if an earlier part should have refused
it: refuse it here, by name.

And for a criterion you saw fail and put down to a library or to the bean's wording. Look
for the setting that makes the library behave, and try it, before you call it impossible.

If you try hard and nothing is wrong, keep the tests that cover something new, change no
source, and say what you tried. Inventing a defect is worse than finding none.
