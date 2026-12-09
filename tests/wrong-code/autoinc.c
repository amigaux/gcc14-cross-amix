/* autoinc.c -- unsigned compares of array elements with a constant whose
   low bits are all ones or all zeros, in loops where auto_inc_dec has
   already made the element's address a post-increment.  combine narrowed
   such a compare to the element's high part and kept the post-increment,
   which then stepped by the narrow size (toolchain/patches/gcc-0004):

	cmp.w #31,(%a0)+		| lo[i] < 0x00200000, 4-byte elements

   The loop walks half elements and reads the low half of lo[0] as lo[1].
   lohi is the kernel's heap-mode test (memreg_setup) reduced; the others
   are the forms the 16-bit, 64-bit, ">" and mask cases took.

   The function names say the element width, which test-wrong-code.sh
   reads: in an e32_ function no byte or word compare may use (%aN)+, in
   an e16_ function no byte compare.  The e64_ function is checked by its
   run only: a correct high-word test may use (%aN)+ with a second step.  */
#include "rt.h"

unsigned long lo[17], hi[17], ul[17];
unsigned short us[17];
unsigned long long uq[17];
int n;

NOIPA int
e32_lohi (void)
{
  int i, heap = 1;
  for (i = 0; i < n; i++)
    if (lo[i] < 0x00200000 || hi[i] > 0x08000000)
      heap = 0;
  return heap;
}

NOIPA int
e32_count_lt (void)
{
  int i, c = 0;
  for (i = 0; i < n; i++)
    if (lo[i] < 0x00200000)
      c++;
  return c;
}

NOIPA int
e32_count_gt (void)
{
  int i, c = 0;
  for (i = 0; i < n; i++)
    if (ul[i] > 0x00ffffff)
      c++;
  return c;
}

NOIPA int
e32_count_mask (void)
{
  int i, c = 0;
  for (i = 0; i < n; i++)
    if ((ul[i] & 0xffff0000) == 0)
      c++;
  return c;
}

NOIPA int
e16_count_lt (void)
{
  int i, c = 0;
  for (i = 0; i < n; i++)
    if (us[i] < 0x2000)
      c++;
  return c;
}

NOIPA int
e64_count_lt (void)
{
  int i, c = 0;
  for (i = 0; i < n; i++)
    if (uq[i] < 0x100000000ULL)
      c++;
  return c;
}
