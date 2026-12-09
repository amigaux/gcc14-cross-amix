#include "rt.h"

extern unsigned long lo[17], hi[17], ul[17];
extern unsigned short us[17];
extern unsigned long long uq[17];
extern int n;

int e32_lohi (void);
int e32_count_lt (void);
int e32_count_gt (void);
int e32_count_mask (void);
int e16_count_lt (void);
int e64_count_lt (void);

/* The reference results read every element through a volatile access,
   which combine never narrows.  */
#define V(a, i) (((const volatile __typeof__ ((a)[0]) *) (a))[i])

static unsigned long seed;

static unsigned long
next (void)
{
  seed = seed * 1103515245UL + 12345UL;
  return seed;
}

/* Pattern 0 has an element's low half zero and its high half too large,
   so a walk by half elements finds a "small" one that is not there;
   pattern 1 alternates small and large values; 2 and 3 are random, with
   the high part often zero.  */
static unsigned long
value (int pattern, int i)
{
  unsigned long r;
  switch (pattern)
    {
    case 0:
      return 0x00400000UL + ((unsigned long) i << 24);
    case 1:
      return (i & 1) ? 0x00000010UL : 0x7fff0000UL;
    default:
      r = next ();
      return (r & 0x100) ? (r >> 16) : r;
    }
}

int
autoinc_check (void)
{
  int pattern, i, want;

  for (pattern = 0; pattern < 4; pattern++)
    for (n = 1; n <= 17; n++)
      {
	seed = 7 * pattern + n;
	for (i = 0; i < 17; i++)
	  {
	    lo[i] = value (pattern, i);
	    hi[i] = value (pattern, 16 - i) >> 4;
	    ul[i] = value (pattern, i) ^ 0x00ff0000UL;
	    us[i] = (unsigned short) (value (pattern, i) >> 3);
	    uq[i] = ((unsigned long long) value (pattern, i) << 16) | i;
	  }

	want = 1;
	for (i = 0; i < n; i++)
	  if (V (lo, i) < 0x00200000 || V (hi, i) > 0x08000000)
	    want = 0;
	CHECK (e32_lohi () == want);

	want = 0;
	for (i = 0; i < n; i++)
	  want += V (lo, i) < 0x00200000;
	CHECK (e32_count_lt () == want);

	want = 0;
	for (i = 0; i < n; i++)
	  want += V (ul, i) > 0x00ffffff;
	CHECK (e32_count_gt () == want);

	want = 0;
	for (i = 0; i < n; i++)
	  want += (V (ul, i) & 0xffff0000) == 0;
	CHECK (e32_count_mask () == want);

	want = 0;
	for (i = 0; i < n; i++)
	  want += V (us, i) < 0x2000;
	CHECK (e16_count_lt () == want);

	want = 0;
	for (i = 0; i < n; i++)
	  want += V (uq, i) < 0x100000000ULL;
	CHECK (e64_count_lt () == want);
      }
  return failures;
}
