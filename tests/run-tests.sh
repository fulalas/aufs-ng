#!/bin/bash
set -u

# GUEST SIDE - runs as PID 1 inside UML
guest_main() {
	export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
	# mount/umount/poweroff helper, compiled and staged beside this
	# script by the host side: m TYPE SRC TGT [DATA] [FLAGS] | -u TGT | -o
	local M
	M="$(dirname "$0")/mnt"

	$M proc proc /proc
	$M tmpfs tmpfs /dev
	mknod /dev/null c 1 3 2>/dev/null
	$M tmpfs tmpfs /mnt
	$M sysfs sysfs /sys

	N=0; TOTAL=212; PASS=0; FAIL=0
	ok()  { N=$((N+1)); PASS=$((PASS+1))
		printf '%d/%d - %s... \033[1;32mPASSED\033[0m\n' "$N" "$TOTAL" "$1"; }
	bad() { N=$((N+1)); FAIL=$((FAIL+1))
		printf '%d/%d - %s... \033[1;31mFAILED\033[0m\n' "$N" "$TOTAL" "$1"
		echo "TEST-FAIL: $1"; }
	check() { local desc="$1"; shift
		if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi; }
	wait_file() { local i
		for i in $(seq 1 250); do
			[ -e "$1" ] && return 0
			kill -0 "$2" 2>/dev/null || return 1
			sleep .02
		done; return 1; }
	wait_until() { local i
		for i in $(seq 1 250); do
			"$@" 2>/dev/null && return 0
			sleep .02
		done; return 1; }
	checkfail() { local desc="$1"; shift
		if "$@" >/dev/null 2>&1; then bad "$desc"; else ok "$desc"; fi; }
	si_of() { sed -n "s|.* $1 aufs .*si=\([0-9a-f]*\).*|\1|p" /proc/mounts; }
	nbr_of() { ls /sys/fs/aufs/si_$1 | grep -c '^br'; }

	W=/mnt/w; L1=/mnt/l1; L2=/mnt/l2; L3=/mnt/l3; U=/mnt/union
	mkdir -p $W $L1 $L2 $L3 $U
	for d in $W $L1 $L2 $L3; do $M tmpfs tmpfs $d; done

	### populate lowers (before mount; lowers are never written through union)
	mkdir -p $L1/dir $L1/bin $L2/dir
	echo l1-file  > $L1/dir/file
	echo l1-only  > $L1/only1
	echo l2-file  > $L2/dir/file
	echo l2-only  > $L2/only2
	echo oldtool  > $L1/bin/tool
	echo linkdata > $L1/a
	ln $L1/a $L1/b

	echo "=== 1. mount + basic merge ==="
	$M aufs aufs $U "br:$W=rw:$L1=ro:$L2=ro,udba=reval" || { bad "mount"; echo FATAL; $M -o; }
	ok "mount"
	check "merge: l1 wins dir/file"      grep -q l1-file $U/dir/file
	check "merge: only1 visible"         test -f $U/only1
	check "merge: only2 visible"         test -f $U/only2
	# -a on purpose: plain ls hides every dotted name, so without it
	# this check cannot fail whatever readdir returns
	ls -a $U | grep -q '^\.wh\.' && bad "no .wh. in readdir" || ok "no .wh. in readdir"

	echo "=== 2. write / whiteout / resurrect ==="
	echo upper > $U/newfile
	check "create lands in rw branch"    test -f $W/newfile
	rm $U/only1
	check "whiteout created"             test -f $W/.wh.only1
	checkfail "deleted name gone"        test -e $U/only1
	echo recreated > $U/only1
	check "recreate over whiteout"       grep -q recreated $U/only1
	check "whiteout removed on recreate" test ! -e $W/.wh.only1

	echo "=== 3. last-added-wins on cached positive (the add=1 fix) ==="
	cat $U/bin/tool >/dev/null                      # cache the dentry
	grep -q oldtool $U/bin/tool || bad "precondition"
	mkdir -p $L3/bin; echo newtool > $L3/bin/tool
	$M aufs aufs $U "add=1:$L3=rr" 32 || bad "remount add=1"
	grep -q newtool $U/bin/tool \
		&& ok "cached positive re-resolves to new branch" \
		|| bad "cached positive re-resolves to new branch (still $(cat $U/bin/tool))"
	$M aufs aufs $U "del=$L3" 32 || bad "remount del"
	grep -q oldtool $U/bin/tool \
		&& ok "removal restores old resolution" \
		|| bad "removal restores old resolution"

	echo "=== 4. negative dentry + branch add ==="
	test -e $U/bin/ghost; :                          # cache negative
	echo boo > $L3/bin/ghost
	$M aufs aufs $U "add=1:$L3=rr" 32
	check "cached negative re-resolves"  grep -q boo $U/bin/ghost
	$M aufs aufs $U "del=$L3" 32

	echo "=== 5. out-of-band chmod enforcement (attr re-sync fix) ==="
	echo secret > $U/dir/priv                        # goes to upper
	chmod 644 $U/dir/priv
	cat $U/dir/priv >/dev/null                       # cache with 0644
	chmod 000 $W/dir/priv                            # out-of-band, via branch
	chroot --userspec=65534:65534 / /bin/cat $U/dir/priv >/dev/null 2>&1 \
		&& bad "chmod-through-branch enforced for non-root" \
		|| ok  "chmod-through-branch enforced for non-root"
	chmod 644 $W/dir/priv
	chroot --userspec=65534:65534 / /bin/cat $U/dir/priv >/dev/null 2>&1 \
		&& ok "chmod back to 644 re-allows" || bad "chmod back to 644 re-allows"

	echo "=== 6. hardlink sibling unlink (plink-less fix) ==="
	echo modified > $U/a                             # copy-up of a
	check "sibling b still visible"      test -f $U/b
	rm $U/b && ok "unlink of hardlink sibling succeeds" || bad "unlink of hardlink sibling succeeds"
	checkfail "b gone from union"        test -e $U/b
	check "a keeps upper content"        grep -q modified $U/a

	echo "=== 7. ENOSPC mkdir-over-whiteout retry (cleanup fix) ==="
	mkdir -p /mnt/tiny /mnt/tinyl /mnt/tinyu
	$M tmpfs tmpfs /mnt/tiny "nr_inodes=16"
	$M tmpfs tmpfs /mnt/tinyl
	mkdir -p /mnt/tinyl/d; echo x > /mnt/tinyl/d/inside
	$M aufs aufs /mnt/tinyu "br:/mnt/tiny=rw:/mnt/tinyl=ro"
	rm -rf /mnt/tinyu/d                              # delete covered dir -> whiteout
	test -f /mnt/tiny/.wh.d || bad "precondition: whiteout for d"
	i=0; while echo > /mnt/tiny/f$i 2>/dev/null; do i=$((i+1)); done   # exhaust inodes
	rm /mnt/tiny/f$((i-1))                           # leave exactly 1 free inode
	mkdir /mnt/tinyu/d 2>/dev/null && bad "mkdir must fail (marker ENOSPC)" \
		|| ok "mkdir fails cleanly under ENOSPC"
	test -f /mnt/tiny/.wh.d && ok "whiteout restored after failure" || bad "whiteout restored after failure"
	test -e /mnt/tiny/d && bad "no leftover upper dir" || ok "no leftover upper dir"
	rm -f /mnt/tiny/f*                               # free space
	mkdir /mnt/tinyu/d && ok "retry after ENOSPC succeeds (was EEXIST)" \
		|| bad "retry after ENOSPC succeeds (was EEXIST)"
	checkfail "opaque: lower 'inside' hidden" test -e /mnt/tinyu/d/inside
	$M -u /mnt/tinyu

	echo "=== 8. rename rollback with lower-only victim (had_victim fix) ==="
	$M -u /mnt/tiny; $M tmpfs tmpfs /mnt/tiny "nr_inodes=16"
	mkdir -p /mnt/tinyl2; $M tmpfs tmpfs /mnt/tinyl2
	echo lower-old > /mnt/tinyl2/old; echo lower-target > /mnt/tinyl2/target
	$M aufs aufs /mnt/tinyu "br:/mnt/tiny=rw:/mnt/tinyl2=ro"
	echo upper-old > /mnt/tinyu/old                  # upper 'old' shadows lower 'old'
	grep -q upper-old /mnt/tinyu/old || bad "precondition: upper old"
	i=0; while echo > /mnt/tiny/f$i 2>/dev/null; do i=$((i+1)); done   # 0 free inodes
	mv /mnt/tinyu/old /mnt/tinyu/target 2>/dev/null \
		&& bad "mv must fail (whiteout ENOSPC, rollback)" \
		|| ok  "mv fails cleanly when whiteout cannot be created"
	grep -q upper-old /mnt/tinyu/old 2>/dev/null \
		&& ok "rename rolled back: old keeps upper content" \
		|| bad "rename rolled back: old keeps upper content (got: $(cat /mnt/tinyu/old 2>&1))"
	grep -q lower-target /mnt/tinyu/target 2>/dev/null \
		&& ok "target still shows lower content" \
		|| bad "target still shows lower content"
	rm -f /mnt/tiny/f*
	$M -u /mnt/tinyu; $M -u /mnt/tiny

	echo "=== 9. udba remount + negative reval flip ==="
	mkdir -p /mnt/nu /mnt/nw /mnt/nl
	$M tmpfs tmpfs /mnt/nw; $M tmpfs tmpfs /mnt/nl
	echo x > /mnt/nl/seed
	$M aufs aufs /mnt/nu "br:/mnt/nw=rw:/mnt/nl=ro,udba=none"
	grep " /mnt/nu " /proc/mounts | grep -q udba=none && ok "udba=none shown" || bad "udba=none shown"
	test -e /mnt/nu/oob; :                          # cache negative
	echo surprise > /mnt/nw/oob                     # out-of-band create in rw branch
	test -e /mnt/nu/oob && bad "udba=none keeps stale negative" || ok "udba=none keeps stale negative"
	$M aufs aufs /mnt/nu "udba=reval" 32 || bad "remount udba"
	grep " /mnt/nu " /proc/mounts | grep -q udba=reval && ok "remounted udba shown" || bad "remounted udba shown"
	test -e /mnt/nu/oob && ok "udba=reval detects out-of-band create (remount applied)" \
		|| bad "udba=reval detects out-of-band create (remount applied)"
	$M -u /mnt/nu

	echo "=== 10. read-only rw-branch rejected at mount ==="
	mkdir -p /mnt/robr /mnt/rou
	$M tmpfs tmpfs /mnt/robr
	$M tmpfs none /mnt/robr "" 33                   # remount,ro
	$M aufs aufs /mnt/rou "br:/mnt/robr=rw:$L1=ro" 2>/dev/null \
		&& bad "ro rw-branch mount rejected" || ok "ro rw-branch mount rejected"

	echo "=== 11. add/del + pinned cwd stress (race regression) ==="
	( cd $U/dir && for i in $(seq 1 400); do stat $U >/dev/null 2>&1; stat . >/dev/null 2>&1; ls $U/bin >/dev/null 2>&1; cat /proc/mounts >/dev/null 2>&1; done ) &
	SPID=$!
	sfail=0
	for i in $(seq 1 25); do
		$M aufs aufs $U "add=1:$L3=rr" 32 2>/dev/null || sfail=$((sfail+1))
		stat $U >/dev/null 2>&1; ls $U >/dev/null 2>&1
		$M aufs aufs $U "del=$L3" 32 2>/dev/null || sfail=$((sfail+1))
	done
	wait $SPID
	[ $sfail = 0 ] && ok "add/del stress with pinned cwd survived" \
		|| bad "add/del stress with pinned cwd survived ($sfail remounts failed)"

	echo "=== 12. lookup/readdir agreement after add ==="
	mkdir -p $L3/dir; echo l3wins > $L3/dir/file
	cat $U/dir/file >/dev/null                       # cache l1's file
	$M aufs aufs $U "add=1:$L3=rr" 32
	CAT=$(cat $U/dir/file)
	[ "$CAT" = "l3wins" ] && ok "lookup honors new branch after add" || bad "lookup honors new branch after add (got $CAT)"
	$M aufs aufs $U "del=$L3" 32

	echo "=== 13. branch add hides a cached lower-only dir (whiteout) ==="
	mkdir -p $L1/wdir; echo winside > $L1/wdir/wfile
	cat $U/wdir/wfile >/dev/null 2>&1                # cache dir + child
	test -d $U/wdir || bad "precondition: wdir cached"
	touch $L3/.wh.wdir                               # whiteout in the to-be-top branch
	$M aufs aufs $U "add=1:$L3=rr" 32
	test -e $U/wdir && bad "whiteouted dir hidden after add" || ok "whiteouted dir hidden after add"
	ls $U | grep -q '^wdir$' && bad "readdir agrees dir is hidden" || ok "readdir agrees dir is hidden"
	$M aufs aufs $U "del=$L3" 32
	grep -q winside $U/wdir/wfile 2>/dev/null \
		&& ok "dir returns after branch removal" || bad "dir returns after branch removal"
	rm -f $L3/.wh.wdir
	mkdir -p $L1/cdir; echo cinside > $L1/cdir/cfile
	touch $U/cdir/cnew
	cat $U/cdir/cfile >/dev/null
	exec 8<$U/cdir
	touch $L3/.wh.cdir
	$M aufs aufs $U "add=1:$L3=rr" 32
	checkfail "whiteout in added branch hides lower files of a copied-up dir" \
		test -e $U/cdir/cfile
	cls=$(ls $U/cdir) && ! printf '%s\n' "$cls" | grep -q '^cfile$' \
		&& ok "readdir of the copied-up dir agrees after add" \
		|| bad "readdir of the copied-up dir agrees after add"
	check "copied-up dir keeps its own files after add" test -e $U/cdir/cnew
	$M aufs aufs $U "del=$L3" 32
	check "lower files of the copied-up dir return after branch removal" \
		grep -q cinside $U/cdir/cfile
	exec 8<&-
	rm -f $L3/.wh.cdir

	echo "=== 14. branch add shadows a cached dir with a file ==="
	mkdir -p $L1/sdir; echo sinside > $L1/sdir/sfile
	cat $U/sdir/sfile >/dev/null 2>&1                # cache dir + child
	echo shadow > $L3/sdir                           # same-named FILE in new top branch
	$M aufs aufs $U "add=1:$L3=rr" 32
	grep -q shadow $U/sdir 2>/dev/null \
		&& ok "file shadows cached dir after add" \
		|| bad "file shadows cached dir after add (got: $(ls -ld $U/sdir 2>&1))"
	test -d $U/sdir && bad "shadowed path is not a dir" || ok "shadowed path is not a dir"
	$M aufs aufs $U "del=$L3" 32
	grep -q sinside $U/sdir/sfile 2>/dev/null \
		&& ok "dir returns after shadow branch removal" || bad "dir returns after shadow branch removal"
	rm -f $L3/sdir

	echo "=== 15. rmdir of dir whose upper vanished out-of-band still fails ==="
	mkdir -p $L1/odir                                # empty lower-only dir
	mkdir $U/odir/sub 2>/dev/null                    # copy-up odir (gains upper)
	rmdir $U/odir/sub
	test -d $W/odir || bad "precondition: odir upper exists"
	mv $W/odir $W/odir-renamed                       # out-of-band rename in rw branch
	rmdir $U/odir 2>/dev/null && bad "rmdir fails when upper dir vanished" \
		|| ok "rmdir fails when upper dir vanished"
	test -f $W/.wh.odir && bad "whiteout rolled back on failed rmdir" \
		|| ok "whiteout rolled back on failed rmdir"
	mv $W/odir-renamed $W/odir                       # restore
	echo upper-only > $U/oobren
	cat $U/oobren >/dev/null
	mv $W/oobren $W/oobren2
	checkfail "out-of-band rename of an upper-only file drops the old name" \
		test -e $U/oobren
	check "out-of-band rename of an upper-only file shows the new name" \
		grep -q upper-only $U/oobren2
	rm -f $W/oobren2

	echo "=== 16. copy-up fidelity: data, mode, owner, st_ino ==="
	# A multi-block file (~288 KiB) so the copy-up data loop runs many
	# iterations; mode/owner set on the lower so we can prove they survive.
	seq 1 50000 > $L1/cu
	chmod 640 $L1/cu
	chown 65534:65534 $L1/cu
	INO1=$(stat -c %i $U/cu)                          # union ino before copy-up
	exec 4>>"$U/cu"; exec 4>&-                        # append-open (no data) -> copy-up
	check "copy-up occurred (upper exists)"      test -f $W/cu
	# compare the UPPER copy against the lower origin (not via the union,
	# which would be vacuous if copy-up silently did nothing)
	check "copy-up preserves file data byte-for-byte" cmp -s $W/cu $L1/cu
	[ "$(stat -c %a $W/cu)" = 640 ] \
		&& ok "copy-up preserves mode" || bad "copy-up preserves mode"
	[ "$(stat -c %u $W/cu)" = 65534 ] \
		&& ok "copy-up preserves owner" || bad "copy-up preserves owner"
	[ "$(stat -c %i $U/cu)" = "$INO1" ] \
		&& ok "st_ino stable across copy-up" \
		|| bad "st_ino stable across copy-up (was $INO1, now $(stat -c %i $U/cu))"

	echo "=== 17. symlink: read (get_link) and copy-up ==="
	# Reading guards aufsng_get_link()/aufsng_path_real() on a lower-only
	# symlink (numlower>0, no upper).  Copy-up guards aufsng_set_attr_from()
	# skipping ATTR_MODE for symlinks: without that, any setattr on a
	# symlink (here touch -h) fails with EOPNOTSUPP and never copies up.
	ln -s /some/target/path $L1/sl
	[ "$(readlink $U/sl)" = /some/target/path ] \
		&& ok "lower symlink read through union" \
		|| bad "lower symlink read through union"
	touch -h $U/sl 2>/dev/null                       # setattr -> in-place copy-up
	check "symlink copied up (upper is a symlink)"  test -L "$W/sl"
	[ "$(readlink $W/sl 2>/dev/null)" = /some/target/path ] \
		&& ok "copied-up symlink target correct" \
		|| bad "copied-up symlink target correct"
	[ "$(readlink $U/sl)" = /some/target/path ] \
		&& ok "symlink target intact after copy-up" \
		|| bad "symlink target intact after copy-up"

	echo "=== 18. merged directory link count (getattr) ==="
	# md exists in two lower branches with distinct subdirs; the union's
	# nlink must fold in every branch, as aufsng_getattr computes it.
	mkdir -p $L1/md/s1 $L1/md/s2 $L2/md/s3
	exp=$(( $(stat -c %h $L1/md) + $(stat -c %h $L2/md) - 2 ))
	[ "$(stat -c %h $U/md)" = "$exp" ] \
		&& ok "merged dir nlink counts all branches" \
		|| bad "merged dir nlink counts all branches (got $(stat -c %h $U/md), want $exp)"

	echo "=== 19. hardlink siblings vs branch add (per-name revalidation) ==="
	# ha and hb share one union inode; the added branch whiteouts ONLY
	# hb.  Both dentries are PINNED with open fds across the remount:
	# this kernel's reconfigure_super() shrinks the dcache on every
	# remount, so unpinned dentries get flushed by the VFS itself and
	# only pinned ones exercise aufs-ng's own revalidation.  ha is
	# then deliberately revalidated first: with a shared (per-inode)
	# generation stamp, ha's pass would mask hb's needed re-check and
	# hb would stay visible - the gate must be per-name (d_time).
	echo hardlinked > $L1/ha
	ln $L1/ha $L1/hb
	exec 8<$U/ha 9<$U/hb                             # pin both dentries
	touch $L3/.wh.hb                                 # new branch hides ONLY hb
	$M aufs aufs $U "add=1:$L3=rr" 32
	cat $U/ha >/dev/null 2>&1                        # sibling revalidates FIRST
	check "hardlink ha still visible after add" grep -q hardlinked $U/ha
	checkfail "whiteouted sibling hb hidden after add" test -e $U/hb
	exec 8<&- 9<&-
	$M aufs aufs $U "del=$L3" 32
	check "hb returns after branch removal" grep -q hardlinked $U/hb
	rm -f $L3/.wh.hb

	echo "=== 20. option validation (udba, add index, branch overlap) ==="
	# Each of these used to be silently accepted: a udba typo mapped to
	# udba=none (disabling revalidation), add=N with N>1 honored the
	# position in the root stack only, and overlapping branches made a
	# whiteout in one branch double as a live marker in the other.
	U2=/mnt/union2; mkdir -p $U2
	checkfail "invalid udba value rejected at mount" \
		$M aufs aufs $U2 "br:$W=rw:$L1=ro,udba=revl"
	checkfail "nested branch rejected at mount" \
		$M aufs aufs $U2 "br:$W=rw:$L1=ro:$L1/dir=ro"
	checkfail "duplicate branch rejected at mount" \
		$M aufs aufs $U2 "br:$W=rw:$L1=ro:$L1=ro"
	CI=/mnt/ci; mkdir -p $CI
	$M tmpfs tmpfs $CI casefold
	mkdir $CI/fold $CI/plain
	chattr +F $CI/fold 2>/dev/null
	echo folded > $CI/fold/Mixed
	grep -qs folded $CI/fold/mixed || bad "precondition: casefold folder"
	checkfail "case-insensitive folder rejected as a branch" \
		$M aufs aufs $U2 "br:$CI/fold=rw"
	check "plain folder of a casefold filesystem accepted as a branch" \
		$M aufs aufs $U2 "br:$CI/plain=rw"
	while $M -u $U2 2>/dev/null; do :; done
	$M -u $CI
	checkfail "add=2: rejected on remount" \
		$M aufs aufs $U "add=2:$L3=rr" 32
	check "union unharmed by rejected options" grep -q l1-file $U/dir/file

	echo "=== 21. fallocate passthrough ==="
	check "fallocate on a union file succeeds" fallocate -l 65536 $U/falloc
	[ "$(stat -c %s $U/falloc 2>/dev/null)" = 65536 ] \
		&& ok "fallocated size visible through union" \
		|| bad "fallocated size visible through union (got $(stat -c %s $U/falloc))"

	echo "=== 22. remove both hardlink sibling names (nlink fix) ==="
	# pa is copied up (shared union inode gains pa's upper), pb's
	# removal is whiteout-only (no real link named pb exists in the rw
	# branch).  The whiteout-only step used to drop_nlink() the shared
	# inode to 0 anyway, so the later rm of pa underflowed nlink with a
	# WARN - which the dmesg judgment below would now catch.
	echo pairdata > $L1/pa
	ln $L1/pa $L1/pb
	chmod 600 $U/pa                                  # trigger copy-up of pa
	check "sibling pb readable after pa copy-up" grep -q pairdata $U/pb
	rm $U/pb                                         # whiteout-only removal
	rm $U/pa                                         # real upper unlink
	checkfail "pa gone after removing both names" test -e $U/pa
	checkfail "pb gone after removing both names" test -e $U/pb

	echo "=== 23. copied-up hardlink sibling vs branch add ==="
	# Same shape as section 19, but ga is COPIED UP first, so the
	# shared union inode carries an upper (under the name ga).  gb's
	# revalidation used to trust that per-inode upper and return early,
	# skipping the per-name gates entirely: the added branch's .wh.gb
	# was never seen and gb stayed visible, serving ga's upper content.
	echo genesis > $L1/ga
	ln $L1/ga $L1/gb
	chmod 600 $U/ga                                  # shared inode gains ga's upper
	exec 8<$U/ga 9<$U/gb                             # pin both dentries
	touch $L3/.wh.gb                                 # new branch hides ONLY gb
	$M aufs aufs $U "add=1:$L3=rr" 32
	cat $U/ga >/dev/null 2>&1                        # upper name revalidates first
	check "copied-up ga still visible after add" grep -q genesis $U/ga
	checkfail "whiteouted sibling gb hidden despite shared upper" test -e $U/gb
	exec 8<&- 9<&-
	$M aufs aufs $U "del=$L3" 32
	check "gb returns after branch removal" grep -q genesis $U/gb
	rm -f $L3/.wh.gb

	echo "=== 24. out-of-band unlink of the upper copy (stale-upper heal) ==="
	# heal0 is copied up with new content, then its upper copy is
	# removed directly in the rw branch.  udba=reval promises the lower
	# resurfaces; the lookup heal used to re-adopt the dead upper
	# forever instead - reads served the deleted content and a write
	# open skipped copy-up, writing into the unlinked inode.
	echo v1 > $L1/heal0
	echo v2 > $U/heal0                               # copy-up + modify
	grep -q v2 $W/heal0 || bad "precondition"
	rm $W/heal0                                      # out-of-band upper unlink
	check "lower resurfaces after out-of-band upper unlink" grep -q v1 $U/heal0
	echo v3 > $U/heal0                               # must copy up afresh
	check "write after resurface lands in rw branch" grep -q v3 $W/heal0

	echo "=== 25. branch removal with a deleted-but-open file ==="
	# A file provided only by the branch being removed is deleted
	# through the union while a process still holds it open.  The
	# removal used to fail the whole remount with EBUSY; now the fd
	# keeps working (deleted-while-open semantics) and the branch
	# goes away, with its mount pinned until the inode is evicted.
	echo delme > $L3/delme
	$M aufs aufs $U "add=1:$L3=rr" 32 || bad "remount add (deleted-open)"
	exec 8<$U/delme                          # pin with an open fd
	rm $U/delme                              # delete through the union
	$M aufs aufs $U "del=$L3" 32 \
		&& ok "removal succeeds with deleted-but-open file" \
		|| bad "removal succeeds with deleted-but-open file"
	read -r DAT <&8
	[ "$DAT" = delme ] \
		&& ok "open fd still reads the deleted file's data" \
		|| bad "open fd still reads the deleted file's data (got '$DAT')"
	exec 8<&-
	rm -f $L3/delme $W/.wh.delme

	echo "=== 26. opaque lower dir removed while pinned ==="
	# L3/od carries .wh..wh..opq, hiding L1/od's content; the union
	# dir is pinned across del=L3.  The rebuilt stack used to be a
	# pure filter (it could only shrink), so the pinned dir kept an
	# empty merge while a fresh lookup of the same path re-merged
	# L1/od - two answers for one path until eviction.
	mkdir -p $L1/od; echo under > $L1/od/l1file
	mkdir -p $L3/od; touch $L3/od/.wh..wh..opq; echo over > $L3/od/l3file
	$M aufs aufs $U "add=1:$L3=rr" 32 || bad "remount add (opaque dir)"
	test -e $U/od/l1file && bad "opaque add hides lower file" \
		|| ok "opaque add hides lower file"
	exec 8<$U/od                             # pin the dir
	cat $U/od/l3file >/dev/null 2>&1
	$M aufs aufs $U "del=$L3" 32 || bad "remount del with pinned opaque dir"
	grep -q under $U/od/l1file 2>/dev/null \
		&& ok "pinned dir re-merges branches the opaque marker hid" \
		|| bad "pinned dir re-merges branches the opaque marker hid"
	ls $U/od 2>/dev/null | grep -q l1file \
		&& ok "readdir of pinned dir shows re-merged content" \
		|| bad "readdir of pinned dir shows re-merged content"
	exec 8<&-
	rm -rf $L3/od

	echo "=== 27. branch removal with a deleted-but-open directory ==="
	# Test 25's case for a DIRECTORY: a dir provided only by the branch
	# being removed is rmdir'ed through the union while a process still
	# holds it open.  rmdir clears its link count, so no fresh lookup
	# can reach it again - it must take the same pin-only path a
	# deleted-but-open file takes.  It used to wedge the removal
	# instead: ENOENT from copy-up's dead-name early-out, or EBUSY
	# after five futile passes once a parked upper made copy-up a no-op.
	mkdir -p $L3/dgone
	$M aufs aufs $U "add=1:$L3=rr" 32 || bad "remount add (deleted-open dir)"
	test -d $U/dgone || bad "precondition: dgone visible"
	exec 8<$U/dgone                          # pin the dir with an open fd
	rmdir $U/dgone                           # delete through the union
	checkfail "deleted dir gone from union"  test -e $U/dgone
	$M aufs aufs $U "del=$L3" 32 \
		&& ok "removal succeeds with deleted-but-open dir" \
		|| bad "removal succeeds with deleted-but-open dir"
	exec 8<&-
	rmdir $L3/dgone 2>/dev/null; rm -f $W/.wh.dgone

	echo "=== 28. lower branch declared rw is demoted, and warned about ==="
	# AUFS grammar allows "=rw" on any branch; aufs-ng only ever writes
	# branch 0, so a lower "=rw" is accepted but clamped read-only.
	mkdir -p /mnt/dw /mnt/dl /mnt/du
	$M tmpfs tmpfs /mnt/dw; $M tmpfs tmpfs /mnt/dl
	echo lowerdata > /mnt/dl/lf
	# counted, not matched: the ring buffer is never cleared, so only a
	# NEW line proves this mount warned
	warned_before=$(dmesg | grep -c "branch '/mnt/dl' declared rw")
	$M aufs aufs /mnt/du "br:/mnt/dw=rw:/mnt/dl=rw" \
		&& ok "lower =rw accepted (AUFS grammar)" \
		|| bad "lower =rw accepted (AUFS grammar)"
	warned=$(dmesg | grep -c "branch '/mnt/dl' declared rw")
	[ "${warned:-0}" -gt "${warned_before:-0}" ] \
		&& ok "the demoted lower is warned about in the kernel log" \
		|| bad "the demoted lower is warned about in the kernel log"
	echo new > /mnt/du/lf
	check "write to a lower-=rw name lands in branch 0" grep -q new /mnt/dw/lf
	check "the demoted lower branch stays untouched"    grep -q lowerdata /mnt/dl/lf
	check "sysfs shows the demoted lower as ro" \
		grep -qx "/mnt/dl=ro" /sys/fs/aufs/si_$(si_of /mnt/du)/br1
	$M -u /mnt/du

	echo "=== 29. noxino and si= accepted at mount time (aufs compatibility) ==="
	# aufs-ng keeps no inode table, so xino=/noxino are accepted and
	# ignored rather than rejected - real aufs commands carry them.
	mkdir -p /mnt/nxw /mnt/nxu
	$M tmpfs tmpfs /mnt/nxw
	$M aufs aufs /mnt/nxu "br:/mnt/nxw=rw:$L1=ro,noxino" \
		&& ok "noxino accepted at mount time" \
		|| bad "noxino accepted at mount time"
	$M -u /mnt/nxu
	# si= is our own show_options output: a tool re-mounting from
	# /proc/mounts feeds it straight back, so it must parse
	$M aufs aufs /mnt/nxu "br:/mnt/nxw=rw:$L1=ro,si=deadbeef" \
		&& ok "si= accepted at mount time" \
		|| bad "si= accepted at mount time"
	$M -u /mnt/nxu

	# helpers shared by the identity checks below
	same_ino()  { test "$(stat -c %i "$1")" = "$2"; }
	# plant a victim binary in a lower branch and exec it through the
	# union; sets $vpid.  Its name must not be running for the caller's
	# replacement to be the thing under test, so wait for the exec.
	# $2, when given, is a second lower name for the same file - made
	# before the union ever resolves $1, or the union inode caches a
	# link count of 1 and the shared-inode case is never reached.
	spawn_victim() {
		cp "$(command -v sleep)" $L1/bin/$1 && chmod 755 $L1/bin/$1
		[ -n "${2:-}" ] && ln $L1/bin/$1 $L1/bin/$2
		$U/bin/$1 60 &
		vpid=$!
		sleep 1
	}
	reap_victim() { kill $vpid 2>/dev/null; wait $vpid 2>/dev/null; }

	echo "=== 30. re-creating a name over its own running binary ==="
	# What installpkg does when it unpacks over a binary that is
	# running: tar unlinks the name, then re-creates it.  The union
	# inode is keyed by the lower origin, which the re-create resolves
	# to again, so the removal has to take the dead inode out of the
	# hash - otherwise the new file inherits it, along with the
	# deny_write_access() exec took on it, and the first write-open
	# fails with ETXTBSY leaving behind the empty file ->create() made.
	spawn_victim runner
	# without this the whole block passes green when the exec never
	# happened: the re-create then meets no deny_write_access at all
	check "the victim binary is running from the union" test -e /proc/$vpid/exe
	rm -f $U/bin/runner
	echo newtool > $U/bin/runner 2>/dev/null \
		&& ok "re-create over a running binary succeeds" \
		|| bad "re-create over a running binary succeeds"
	check "the re-created file has its data in the rw branch" \
		grep -q newtool $W/bin/runner
	# a reaped-but-unwaited child still answers kill -0, so read the state
	check "the replaced binary keeps running" \
		grep -qE '^State:[[:space:]]+[RS]' /proc/$vpid/status
	reap_victim
	# clean both branches directly: a last rm through the union would
	# leave a whiteout behind for whatever test comes next
	rm -f $L1/bin/runner $W/bin/runner $W/bin/.wh.runner

	echo "=== 31. only a real copy-up inherits a lower's identity ==="
	# A union inode is keyed by the lower it was copied from, so its
	# st_ino survives copy-up and cache eviction.  The link is recorded
	# on the upper by copy-up; sharing a name with a lower does not
	# earn it.  Guessing it from the name gave a re-created file the
	# identity of the one it replaced - and with it the write block
	# exec holds on a running binary.
	# Loud on failure: silently skipping the drop would make every
	# "survives a cache drop" check below pass without testing anything
	drop_caches() {
		sync
		echo 2 > /proc/sys/vm/drop_caches 2>/dev/null ||
			bad "precondition: cannot drop caches"
	}
	# d_ino as getdents reports it, WITHOUT stat'ing the name - the two
	# must agree, and only a readdir-level read can tell whether they do
	dino() { python3 -c 'import os,sys
for e in os.scandir(sys.argv[1]):
    if e.name == sys.argv[2]: print(e.inode())' "$1" "$2"; }
	echo lower-cu > $L1/cumark
	ino_cu=$(stat -c %i $U/cumark)
	echo copied-up > $U/cumark
	# the marker is aufs-ng's own bookkeeping: on disk in the rw branch,
	# and invisible - and unforgeable - through the union
	getfattr -d -m - $W/cumark 2>/dev/null | grep -q aufs_ng \
		&& ok "copy-up writes the marker to the rw branch" \
		|| bad "copy-up writes the marker to the rw branch"
	getfattr -d -m - $U/cumark 2>/dev/null | grep -q aufs_ng \
		&& bad "the copy-up marker is hidden from the union" \
		|| ok "the copy-up marker is hidden from the union"
	checkfail "the copy-up marker cannot be set through the union" \
		setfattr -n trusted.aufs_ng.origin -v x $U/cumark
	drop_caches
	check "st_ino survives copy-up and a cache drop" same_ino $U/cumark "$ino_cu"
	rm -f $U/cumark
	echo re-created > $U/cumark
	checkfail "a re-created name does not inherit the old identity" \
		same_ino $U/cumark "$ino_cu"
	[ "$(dino $U cumark)" = "$(stat -c %i $U/cumark)" ] \
		&& ok "readdir's d_ino agrees with stat on a re-created name" \
		|| bad "readdir's d_ino agrees with stat on a re-created name ($(dino $U cumark) vs $(stat -c %i $U/cumark))"

	mkdir -p $L1/opqdir && echo lower > $L1/opqdir/inner
	rm -rf $U/opqdir && mkdir $U/opqdir
	drop_caches
	[ "$(dino $U opqdir)" = "$(stat -c %i $U/opqdir)" ] \
		&& ok "readdir's d_ino agrees with stat on an opaque dir" \
		|| bad "readdir's d_ino agrees with stat on an opaque dir ($(dino $U opqdir) vs $(stat -c %i $U/opqdir))"

	echo lower-mvt > $L1/mvtarget
	echo lower-mvs > $L1/mvsrc
	ino_mvt=$(stat -c %i $U/mvtarget)
	echo copied-up > $U/mvsrc
	mv $U/mvsrc $U/mvtarget
	drop_caches
	checkfail "a copied-up file moved onto a lower's name keeps its own identity" \
		same_ino $U/mvtarget "$ino_mvt"

	# ... and neither must a second link to that same copied-up inode
	echo lower-lnn > $L1/lnname
	echo lower-lns > $L1/lnsrc
	ino_lnn=$(stat -c %i $U/lnname)
	echo copied-up > $U/lnsrc
	rm -f $U/lnname
	ln $U/lnsrc $U/lnname
	drop_caches
	checkfail "a link onto a lower's name keeps its own identity" \
		same_ino $U/lnname "$ino_lnn"

	echo lower-hl > $L1/hlsrc
	ln $U/hlsrc $U/hlsame
	mkdir $U/hlnew
	ln $U/hlsrc $U/hlnew/hlother
	ino_hl=$(stat -c %i $U/hlsrc)
	check "a link to a layer file has the same st_ino" \
		same_ino $U/hlsame "$ino_hl"
	drop_caches
	check "a link to a layer file has the same st_ino after a cache drop" \
		same_ino $U/hlsame "$ino_hl"
	check "a link in another folder has the same st_ino after a cache drop" \
		same_ino $U/hlnew/hlother "$ino_hl"
	[ "$(dino $U hlsame)" = "$ino_hl" ] \
		&& ok "readdir's d_ino agrees with stat on a link" \
		|| bad "readdir's d_ino agrees with stat on a link ($(dino $U hlsame) vs $ino_hl)"
	[ "$(dino $U/hlnew hlother)" = "$ino_hl" ] \
		&& ok "readdir's d_ino agrees with stat on a link in a new folder" \
		|| bad "readdir's d_ino agrees with stat on a link in a new folder ($(dino $U/hlnew hlother) vs $ino_hl)"
	[ "$(find $U -maxdepth 2 -samefile $U/hlsrc | wc -l)" = 3 ] \
		&& ok "find -samefile sees every name of a link" \
		|| bad "find -samefile sees every name of a link ($(find $U -maxdepth 2 -samefile $U/hlsrc | wc -l))"
	rm $U/hlsrc
	drop_caches
	check "a link keeps its st_ino after the first name is deleted" \
		same_ino $U/hlsame "$ino_hl"

	echo lower-mvk > $L1/mvkeep
	ino_mvk=$(stat -c %i $U/mvkeep)
	echo copied-up > $U/mvkeep
	mv $U/mvkeep $U/hlnew/mvkept
	drop_caches
	check "a renamed copied-up file keeps its st_ino after a cache drop" \
		same_ino $U/hlnew/mvkept "$ino_mvk"
	[ "$(dino $U/hlnew mvkept)" = "$ino_mvk" ] \
		&& ok "readdir's d_ino agrees with stat on a renamed file" \
		|| bad "readdir's d_ino agrees with stat on a renamed file ($(dino $U/hlnew mvkept) vs $ino_mvk)"

	# a lower whose file has two names: the shared union inode stays
	# reachable through the sibling, so the delete cannot retire it -
	# what keeps the re-created name off it is that a created file is
	# keyed on itself and never adopts a lower's identity
	spawn_victim hardrun hardsib
	check "the hardlinked binary is running from the union" \
		test -e /proc/$vpid/exe
	rm -f $U/bin/hardrun
	echo newhard > $U/bin/hardrun 2>/dev/null \
		&& ok "re-create over a running hardlinked binary succeeds" \
		|| bad "re-create over a running hardlinked binary succeeds"
	check "the hardlink sibling keeps its own content" \
		cmp -s $U/bin/hardsib "$(command -v sleep)"
	reap_victim

	# a name moved over a running binary: the mover is a new object, so
	# it must not pick up the replaced one's identity when the dentry
	# is dropped and the name resolved afresh
	spawn_victim mvold
	echo replacement > $U/bin/mvnew
	mv $U/bin/mvnew $U/bin/mvold
	drop_caches
	echo later > $U/bin/mvold 2>/dev/null \
		&& ok "writing to a name moved over a running binary" \
		|| bad "writing to a name moved over a running binary"
	reap_victim

	rm -rf $L1/opqdir $W/opqdir $W/.wh.opqdir
	rm -f $L1/cumark $L1/mvtarget $L1/mvsrc $L1/lnname $L1/lnsrc
	rm -f $L1/hlsrc $L1/mvkeep $W/hlsame $W/.wh.hlsrc $W/.wh.mvkeep
	rm -rf $W/hlnew
	rm -f $L1/bin/hardrun $L1/bin/hardsib $L1/bin/mvold
	rm -f $W/cumark $W/mvtarget $W/lnname $W/lnsrc $W/.wh.lnname
	rm -f $W/bin/hardrun $W/bin/mvold $W/bin/.wh.hardrun

	echo "=== 32. many branches (a live system loads hundreds) ==="
	# The slot table used to be sized once at mount, so adds past 128
	# failed with ENOSPC.  MANY crosses that old limit; the branches are
	# plain sibling directories, which is all a branch has to be.
	MANY=140
	mkdir -p /mnt/many
	usi=$(si_of $U)
	nbr=$(nbr_of $usi)
	i=1
	while [ $i -le $MANY ]; do
		mkdir -p /mnt/many/b$i
		echo "b$i" > /mnt/many/b$i/manyfile
		$M aufs aufs $U "add=1:/mnt/many/b$i=rr" 32 || break
		i=$((i+1))
	done
	[ $i -gt $MANY ] \
		&& ok "$MANY branches added past the old fixed slot table" \
		|| bad "$MANY branches added past the old fixed slot table (add $i failed)"
	# add=1 always inserts on top, so the last one added owns the name
	check "the newest of many branches wins the shared name" \
		grep -q "^b$MANY\$" $U/manyfile
	[ "$(nbr_of $usi)" = $((nbr + MANY)) ] \
		&& [ "$(cat /sys/fs/aufs/si_$usi/br1)" = "/mnt/many/b$MANY=rr" ] \
		&& ok "sysfs lists all $MANY added branches, newest as br1" \
		|| bad "sysfs lists all $MANY added branches, newest as br1"
	# Readers with fixed line buffers fail once a mountinfo line fills
	# 4096 bytes, which printing every branch used to do.
	len=$(awk -v m=$U '$5 == m { print length($0); exit }' /proc/self/mountinfo)
	[ -n "$len" ] && [ "$len" -lt 4096 ] \
		&& ok "the mountinfo line stays short with $MANY branches ($len bytes)" \
		|| bad "the mountinfo line stays short with $MANY branches (got ${len:-no line})"
	grep " $U " /proc/mounts | grep -q 'si=' \
		&& ok "the union reports an si= mount id, as aufs does" \
		|| bad "the union reports an si= mount id, as aufs does"
	i=$MANY
	while [ $i -ge 1 ]; do
		$M aufs aufs $U "del=/mnt/many/b$i" 32 || break
		i=$((i-1))
	done
	[ $i -eq 0 ] \
		&& ok "all $MANY branches removed again" \
		|| bad "all $MANY branches removed again (del $i failed)"
	[ "$(nbr_of $usi)" = $nbr ] \
		&& ok "sysfs drops the removed branches" \
		|| bad "sysfs drops the removed branches"
	checkfail "the shared name is gone with the branches" test -e $U/manyfile
	# every slot is free now: the next add must reuse one, not grow
	$M aufs aufs $U "add=1:/mnt/many/b1=rr" 32 \
		&& ok "a freed slot is reused by a later add" \
		|| bad "a freed slot is reused by a later add"
	# Only once every del= succeeded: wiping a still-attached branch's
	# tree would bury the real failure in unrelated noise.
	$M aufs aufs $U "del=/mnt/many/b1" 32 && [ $i -eq 0 ] && rm -rf /mnt/many

	echo "=== 33. set-id files: every path that must drop the bits ==="
	# chown, truncate, write and fallocate all drop set-id bits.  The
	# VFS rewrites the first two into a mode change handed down with a
	# "kill" flag - passing that pair on to the branch hits a BUG()
	# that kills the caller with SIGSEGV and leaves the inode locked;
	# write reaches the same kill without the lock it demands; fallocate
	# ran it as the mounter, whose CAP_FSETID keeps the bits.  Its own
	# union mount: a leaked lock must not wedge the other tests.
	mkdir -p /mnt/sw /mnt/sl /mnt/su
	$M tmpfs tmpfs /mnt/sw
	$M tmpfs tmpfs /mnt/sl
	echo lower-suid > /mnt/sl/lsuid                   # chown copy-up driver
	chmod 4755 /mnt/sl/lsuid
	echo lower-suid2 > /mnt/sl/lsuid2                 # benign copy-up driver
	chmod 4755 /mnt/sl/lsuid2
	$M aufs aufs /mnt/su "br:/mnt/sw=rw:/mnt/sl=ro"

	# set a set-id mode and prove it stuck: without this every "drops
	# the bit" check below could pass vacuously
	setid() { chmod "$2" "$1" && [ "$(stat -c %a "$1")" = "$2" ] \
		|| bad "precondition: mode $2 on $1"; }
	# chown to 65534 must drop the set-id bit and set the new owner
	chown_kills() { # FILE MODE-AFTER DESC
		chown 65534:65534 "$1" \
			&& ok "chown of $3 succeeds" \
			|| bad "chown of $3 succeeds"
		[ "$(stat -c %a "$1")" = "$2" ] \
			&& ok "chown drops the set-id bit of $3" \
			|| bad "chown drops the set-id bit of $3 (mode $(stat -c %a "$1"))"
		[ "$(stat -c %u "$1")" = 65534 ] \
			&& ok "chown of $3 sets the new owner" \
			|| bad "chown of $3 sets the new owner"
	}

	# root append-open: copies up without killing anything (CAP_FSETID),
	# isolating what copy-up itself does to the bits - otherwise
	# "dropped across copy-up" below could mean "copy-up lost the mode"
	exec 4>>/mnt/su/lsuid2; exec 4>&-
	[ "$(stat -c %a /mnt/sw/lsuid2 2>/dev/null)" = 4755 ] \
		&& ok "copy-up preserves the set-uid bit" \
		|| bad "copy-up preserves the set-uid bit (mode $(stat -c %a /mnt/sw/lsuid2 2>/dev/null))"

	echo upper-suid > /mnt/su/usuid                   # set-uid, on the upper
	setid /mnt/su/usuid 4755
	chown_kills /mnt/su/usuid 755 "a set-uid upper file"

	[ "$(stat -c %a /mnt/su/lsuid)" = 4755 ] || bad "precondition: lsuid mode"
	chown_kills /mnt/su/lsuid 755 "a lower-only set-uid file"
	check "the copied-up file keeps its data" grep -q lower-suid /mnt/su/lsuid

	echo upper-sgid > /mnt/su/usgid                   # set-gid, group-executable
	setid /mnt/su/usgid 2775
	chown_kills /mnt/su/usgid 775 "a set-gid file"

	# Unprivileged on purpose from here on: the kernel only drops the
	# set-id bits on truncate, write and fallocate for a caller without
	# CAP_FSETID.  The chown above made 65534 the owner, so it may write.
	setid /mnt/su/usuid 4755
	chroot --userspec=65534:65534 / "$(command -v truncate)" \
			-s 1 /mnt/su/usuid \
		&& ok "truncate of a set-uid file succeeds" \
		|| bad "truncate of a set-uid file succeeds"
	[ "$(stat -c %s /mnt/su/usuid)" = 1 ] \
		&& ok "truncate changed the size" \
		|| bad "truncate changed the size (size $(stat -c %s /mnt/su/usuid))"
	[ "$(stat -c %a /mnt/su/usuid)" = 755 ] \
		&& ok "truncate drops the set-uid bit" \
		|| bad "truncate drops the set-uid bit (mode $(stat -c %a /mnt/su/usuid))"

	# write(2): the kill runs through the union inode's setattr and
	# needs its lock held - unfixed, this WARNs (= panics this guest)
	setid /mnt/su/usuid 4755
	chroot --userspec=65534:65534 / /bin/sh -c \
			"echo x >> /mnt/su/usuid" \
		&& ok "append to a set-uid file succeeds" \
		|| bad "append to a set-uid file succeeds"
	[ "$(stat -c %a /mnt/su/usuid)" = 755 ] \
		&& ok "write drops the set-uid bit" \
		|| bad "write drops the set-uid bit (mode $(stat -c %a /mnt/su/usuid))"

	# fallocate: the kill must run with the CALLER's creds, before the
	# switch to the mounter's
	setid /mnt/su/usuid 4755
	chroot --userspec=65534:65534 / "$(command -v fallocate)" \
			-l 8192 /mnt/su/usuid \
		&& ok "fallocate on a set-uid file succeeds" \
		|| bad "fallocate on a set-uid file succeeds"
	[ "$(stat -c %a /mnt/su/usuid)" = 755 ] \
		&& ok "fallocate drops the set-uid bit" \
		|| bad "fallocate drops the set-uid bit (mode $(stat -c %a /mnt/su/usuid))"

	# truncating a running binary: exec straight from the branch holds
	# the write block on the UPPER inode only, and the truncate path
	# used to check just the union's
	cp "$(command -v sleep)" /mnt/sw/tbin && chmod 755 /mnt/sw/tbin
	/mnt/sw/tbin 60 &
	tpid=$!
	sleep 1
	check "the victim binary runs from the rw branch" test -e /proc/$tpid/exe
	# truncate(2) by path: truncate(1) would open for write, and the
	# OPEN path already honors the upper's write block
	trunc2() { python3 -c "import os; os.truncate('$1', 4)"; }
	checkfail "truncate through the union honors the running binary" \
		trunc2 /mnt/su/tbin
	kill $tpid 2>/dev/null; wait $tpid 2>/dev/null
	trunc2 /mnt/su/tbin \
		&& ok "truncate succeeds once the binary exited" \
		|| bad "truncate succeeds once the binary exited"
	$M -u /mnt/su

	echo "=== 34. an inotify watch on a merged directory survives branch add and removal ==="
	mkdir -p $L1/watchdir $L3/watchdir $L1/rodir $L3/rodir
	echo base > $L1/watchdir/base
	echo added > $L3/watchdir/added
	ready1=/tmp/aufsng-ready1.$$; ready2=/tmp/aufsng-ready2.$$
	evlog=/tmp/aufsng-ev.$$; evlog2=/tmp/aufsng-ev2.$$
	inotify_log() { exec python3 -c 'import ctypes,os,struct,sys
libc=ctypes.CDLL(None, use_errno=True)
fd=libc.inotify_init1(os.O_CLOEXEC)
if fd < 0: raise OSError(ctypes.get_errno(), "inotify_init1")
wd=libc.inotify_add_watch(fd, os.fsencode(sys.argv[1]), 0xfff)
if wd < 0: raise OSError(ctypes.get_errno(), "inotify_add_watch")
open(sys.argv[2], "w").close()
f=open(sys.argv[3], "ab", 0)
while True:
    b=os.read(fd, 4096); o=0
    while o < len(b):
        mask,ck,ln=struct.unpack_from("III", b, o+4)
        name=b"<delete-self>" if mask & 0x400 else b[o+16:o+16+ln].rstrip(b"\0")
        f.write(name+b"\n"); o+=16+ln' "$@"; }
	inotify_log "$U/watchdir" "$ready1" "$evlog" & watch1=$!
	wait_file "$ready1" "$watch1" || bad "precondition: first inotify watch did not start"
	inotify_log "$U/rodir" "$ready2" "$evlog2" & watch2=$!
	wait_file "$ready2" "$watch2" || bad "precondition: second inotify watch did not start"
	ino_before=$(stat -c %i $U/watchdir)
	ino_ro=$(stat -c %i $U/rodir)
	drop_caches
	$M aufs aufs $U "add=1:$L3=rr" 32 || bad "remount add (inotify watched dir)"
	ino_added=$(stat -c %i $U/watchdir)
	[ "$ino_before" != "$ino_added" ] \
		&& ok "add re-numbers the watched directory to the added branch" \
		|| bad "add re-numbers the watched directory to the added branch"
	: > $U/watchdir/after-add
	wait_until grep -qx after-add "$evlog" \
		&& ok "a watch on a merged directory still gets events after an add" \
		|| bad "a watch on a merged directory still gets events after an add"
	$M aufs aufs $U "del=$L3" 32 \
		&& ok "removal succeeds with an inotify-watched directory" \
		|| bad "removal succeeds with an inotify-watched directory"
	check "surviving lower directory remains visible after removal" grep -q base $U/watchdir/base
	checkfail "removed branch content disappears from the merged directory" test -e $U/watchdir/added
	[ "$(stat -c %i $U/watchdir)" = "$ino_before" ] \
		&& ok "inode number returns to the surviving lower's" \
		|| bad "inode number returns to the surviving lower's"
	: > $U/watchdir/after-del
	wait_until grep -qx after-del "$evlog" \
		&& ok "a watch on a merged directory still gets events after a removal" \
		|| bad "a watch on a merged directory still gets events after a removal"
	[ "$(stat -c %i $U/rodir)" = "$ino_ro" ] \
		&& ok "a watched lower-only directory gets its number back after a removal" \
		|| bad "a watched lower-only directory gets its number back after a removal"
	: > $U/rodir/after-del
	wait_until grep -qx after-del "$evlog2" \
		&& ok "a watch on a lower-only directory still gets events after a removal" \
		|| bad "a watch on a lower-only directory still gets events after a removal"
	kill -0 "$watch1" 2>/dev/null && kill -0 "$watch2" 2>/dev/null \
		&& ok "both inotify users remain alive across branch removal" \
		|| bad "both inotify users remain alive across branch removal"
	kill "$watch1" "$watch2" 2>/dev/null; wait "$watch1" "$watch2" 2>/dev/null
	rm -f "$ready1" "$ready2" "$evlog" "$evlog2"
	rm -rf $L1/watchdir $L3/watchdir $W/watchdir $L1/rodir $L3/rodir $W/rodir

	H1=/mnt/h1; H2=/mnt/h2; mkdir -p $H1 $H2
	$M tmpfs tmpfs $H1; $M tmpfs tmpfs $H2
	mkdir -p $L1/hidedir $H2/hidedir
	echo base > $L1/hidedir/base
	echo new > $H2/hidedir/new
	: > $H1/.wh.hidedir
	inotify_log "$U/hidedir" "$ready1" "$evlog" & watch1=$!
	wait_file "$ready1" "$watch1" || bad "precondition: hidden-dir inotify watch did not start"
	drop_caches
	$M aufs aufs $U "add=1:$H1=rr" 32 || bad "remount add (whiteout over watched dir)"
	wait_until grep -qx '<delete-self>' "$evlog" \
		&& ok "a watched directory hidden by an add reports itself deleted" \
		|| bad "a watched directory hidden by an add reports itself deleted"
	checkfail "the hidden directory is gone from the union" test -e $U/hidedir
	$M aufs aufs $U "add=1:$H2=rr" 32 || bad "remount add (re-provide hidden dir)"
	check "a later add provides the directory again" test -f $U/hidedir/new
	checkfail "the whiteout still hides the old lower's files" test -e $U/hidedir/base
	$M aufs aufs $U "del=$H2" 32 || bad "remount del (re-provided hidden dir)"
	$M aufs aufs $U "del=$H1" 32 || bad "remount del (whiteout over watched dir)"
	check "the old lower's files come back once the whiteout is removed" \
		grep -q base $U/hidedir/base
	kill "$watch1" 2>/dev/null; wait "$watch1" 2>/dev/null
	rm -f "$ready1" "$evlog"
	rm -rf $L1/hidedir
	$M -u $H1; $M -u $H2

	echo "=== 35. a deleted-but-pinned directory stays deleted across branch removal ==="
	mkdir -p $L1/gonedir $L3/gonedir
	$M aufs aufs $U "add=1:$L3=rr" 32 || bad "remount add (deleted pinned dir)"
	exec 8<$U/gonedir
	rmdir $U/gonedir || bad "precondition: rmdir of the pinned merged directory"
	$M aufs aufs $U "del=$L3" 32 \
		&& ok "removal succeeds with a deleted-but-pinned directory" \
		|| bad "removal succeeds with a deleted-but-pinned directory"
	checkfail "the deleted name stays gone from the union" test -e $U/gonedir
	$M aufs aufs $U "del=$L1" 32 \
		&& ok "the last provider of a deleted pinned directory can go too" \
		|| bad "the last provider of a deleted pinned directory can go too"
	checkfail "the deleted directory was not copied up to the rw branch" \
		test -e $W/gonedir
	exec 8<&-
	$M aufs aufs $U "add=1:$L1=ro" 32 || bad "remount add (restore L1)"
	rm -f $W/.wh.gonedir
	rm -rf $L1/gonedir $L3/gonedir

	echo "=== 36. a removed branch is released while a merged directory stays in use ==="
	L4=/mnt/l4; mkdir -p $L4; $M tmpfs tmpfs $L4
	mkdir -p $L4/dir; echo l4 > $L4/dir/l4file; : > $L4/marker
	ready=/tmp/aufsng-ready4.$$; gone=/tmp/aufsng-gone4.$$; pinned=/tmp/aufsng-pin4.$$
	python3 -c 'import ctypes,os,struct,sys
libc=ctypes.CDLL(None, use_errno=True)
fd=libc.inotify_init1(os.O_CLOEXEC)
if fd < 0: raise OSError(ctypes.get_errno(), "inotify_init1")
if libc.inotify_add_watch(fd, os.fsencode(sys.argv[1]), 0xfff) < 0:
    raise OSError(ctypes.get_errno(), "inotify_add_watch")
open(sys.argv[2], "w").close()
while True:
    b=os.read(fd, 4096); o=0
    while o < len(b):
        wd,mask,ck,ln=struct.unpack_from("iIII", b, o); o+=16+ln
        if mask & 0x2000:
            open(sys.argv[3], "w").close(); sys.exit(0)' "$L4/marker" "$ready" "$gone" & watch4=$!
	wait_file "$ready" "$watch4" || bad "precondition: branch unmount watch did not start"
	( cd $U/dir && : > "$pinned" && exec sleep 60 ) & pin4=$!
	wait_file "$pinned" "$pin4" || bad "precondition: a cwd pins the merged directory"
	$M aufs aufs $U "add=1:$L4=rr" 32 || bad "remount add (in-use directory)"
	grep -q l4 $U/dir/l4file || bad "precondition: added branch visible in the in-use directory"
	if $M aufs aufs $U "del=$L4" 32; then
		$M -u $L4
		wait_file "$gone" "$watch4" \
			&& ok "the removed branch shuts down while its merged directory stays in use" \
			|| bad "the removed branch shuts down while its merged directory stays in use"
	else
		bad "the removed branch shuts down while its merged directory stays in use"
	fi
	check "the in-use directory keeps its surviving content" grep -q l1-file $U/dir/file
	kill "$pin4" "$watch4" 2>/dev/null; wait "$pin4" "$watch4" 2>/dev/null
	rm -f "$ready" "$gone" "$pinned"

	echo "=== 37. POSIX ACLs of a branch are enforced and kept ==="
	AW=/mnt/aw; AL=/mnt/al; AU=/mnt/au
	mkdir -p $AW $AL $AU
	$M tmpfs tmpfs $AW; $M tmpfs tmpfs $AL
	chmod 755 $AW $AL
	as_u() { setpriv --reuid=12345 --regid=23456 --clear-groups "$@"; }
	nacl() { getfacl -cn "$1" 2>/dev/null | grep -c "^$2"; }
	echo secret > $AL/deny; chown 0:23456 $AL/deny; chmod 600 $AL/deny
	setfacl -m g::---,u:54321:r-- $AL/deny || bad "precondition: ACL on a branch file"
	echo shared > $AL/grant; chmod 600 $AL/grant
	setfacl -m u:12345:r-- $AL/grant
	mkdir $AL/inherit; setfacl -d -m u:12345:rwx $AL/inherit
	mkdir $AL/dflt $AW/dflt; echo plain > $AL/dflt/f
	setfacl -d -m u:54321:rwx $AW/dflt
	$M aufs aufs $AU "br:$AW=rw:$AL=ro" || bad "precondition: ACL union mount"
	checkfail "a group denied by a branch ACL cannot read through the union" \
		as_u cat $AU/deny
	check "a user granted by a branch ACL can read through the union" \
		as_u cat $AU/grant
	[ "$(nacl $AU/grant user:12345:)" = 1 ] \
		&& ok "getfacl through the union shows the branch ACL" \
		|| bad "getfacl through the union shows the branch ACL"
	check "a listed ACL xattr can be read through the union" \
		getfattr -n system.posix_acl_access $AU/grant
	check "setfacl through the union succeeds" setfacl -m u:12345:rw- $AU/grant
	[ "$(nacl $AW/grant user:12345:rw-)" = 1 ] \
		&& ok "setfacl through the union lands in the rw branch" \
		|| bad "setfacl through the union lands in the rw branch"
	setfacl -b $AU/grant
	[ "$(nacl $AW/grant "user:[0-9]")" = 0 ] \
		&& ok "setfacl -b through the union removes the ACL" \
		|| bad "setfacl -b through the union removes the ACL"
	touch $AU/deny
	[ "$(nacl $AW/deny user:54321:)" = 1 ] \
		&& ok "copy-up keeps the ACL" || bad "copy-up keeps the ACL"
	checkfail "a group denied by an ACL still cannot read after copy-up" \
		as_u cat $AU/deny
	touch $AU/inherit/new
	[ "$(nacl $AW/inherit/new user:12345:)" = 1 ] \
		&& ok "a new file inherits a default ACL copied up from a branch" \
		|| bad "a new file inherits a default ACL copied up from a branch"
	touch $AU/dflt/f
	test -f $AW/dflt/f || bad "precondition: copy-up into a folder with a default ACL"
	[ "$(nacl $AW/dflt/f user:54321:)" = 0 ] \
		&& ok "copy-up does not take the rw folder's default ACL" \
		|| bad "copy-up does not take the rw folder's default ACL"
	( umask 027; : > $AU/umfile; mkdir $AU/umdir )
	[ "$(stat -c %a $AU/umfile 2>/dev/null)" = 640 ] \
		&& ok "umask applies to a new file" \
		|| bad "umask applies to a new file (mode $(stat -c %a $AU/umfile 2>/dev/null))"
	[ "$(stat -c %a $AU/umdir 2>/dev/null)" = 750 ] \
		&& ok "umask applies to a new folder" \
		|| bad "umask applies to a new folder (mode $(stat -c %a $AU/umdir 2>/dev/null))"
	$M -u $AU; $M -u $AW
	$M ramfs ramfs $AW; chmod 755 $AW
	$M aufs aufs $AU "br:$AW=rw:$AL=ro" || bad "precondition: union on a rw branch without ACLs"
	touch $AU/deny
	[ "$(stat -c %a $AW/deny 2>/dev/null)" = 600 ] \
		&& ok "copy-up to a branch without ACLs cuts the group bits" \
		|| bad "copy-up to a branch without ACLs cuts the group bits (mode $(stat -c %a $AW/deny 2>/dev/null))"
	checkfail "a group denied by an ACL still cannot read after a copy-up that drops it" \
		as_u cat $AU/deny
	$M -u $AU; $M -u $AW; $M -u $AL

	echo "=== 38. copy-up of a sparse file keeps its holes ==="
	SL=/mnt/spl; SW=/mnt/spw; SU=/mnt/spu
	mkdir -p $SL $SW $SU
	$M tmpfs tmpfs $SL; $M tmpfs tmpfs $SW "size=1m"
	truncate -s 64M $SL/sparse $SL/empty $SL/tail
	printf data | dd of=$SL/sparse bs=4k seek=8192 conv=notrunc status=none
	printf data | dd of=$SL/tail bs=4k seek=16383 conv=notrunc status=none
	yes x | head -c 4194304 > $SL/full
	$M aufs aufs $SU "br:$SW=rw:$SL=ro" || bad "precondition: sparse union mount"
	check "copy-up of a sparse file larger than the rw branch succeeds" \
		touch $SU/sparse
	b=$(stat -c %b $SW/sparse 2>/dev/null)
	[ "$b" -le 64 ] 2>/dev/null \
		&& ok "sparse copy-up writes only the data" \
		|| bad "sparse copy-up writes only the data ($b blocks)"
	check "sparse copy-up keeps size and data" cmp -s $SW/sparse $SL/sparse
	touch $SU/empty
	b=$(stat -c %s:%b $SW/empty 2>/dev/null)
	[ "$b" = 67108864:0 ] \
		&& ok "copy-up of a file that is all hole keeps its size" \
		|| bad "copy-up of a file that is all hole keeps its size ($b)"
	touch $SU/tail
	b=$(stat -c %b $SW/tail 2>/dev/null)
	cmp -s $SW/tail $SL/tail && [ "$b" -le 64 ] 2>/dev/null \
		&& ok "copy-up of a file with data after a hole up to its end" \
		|| bad "copy-up of a file with data after a hole up to its end ($b blocks)"
	( : > $SU/full ) 2>/dev/null \
		&& ok "truncating open of a file larger than the rw branch succeeds" \
		|| bad "truncating open of a file larger than the rw branch succeeds"
	[ "$(stat -c %s $SW/full 2>/dev/null)" = 0 ] \
		&& ok "truncating open leaves an empty upper copy" \
		|| bad "truncating open leaves an empty upper copy ($(stat -c %s $SW/full 2>/dev/null))"
	$M -u $SU; $M -u $SW; $M -u $SL

	echo "=== 39. branch list in /sys/fs/aufs/si_<id>/br<N> ==="
	SY=/mnt/sy
	mkdir -p $SY/w $SY/a $SY/b $SY/b2 "$SY/c d" $SY/u
	for d in $SY/w $SY/a $SY/b "$SY/c d"; do $M tmpfs tmpfs "$d"; done
	(cd /mnt && $M aufs aufs $SY/u "br:sy/w=rw:sy/a=rr:$SY/b=ro") \
		|| bad "precondition: sysfs union mount"
	si=$(si_of $SY/u)
	SD=/sys/fs/aufs/si_$si
	brs() { local i=0 out=
		while [ -e $SD/br$i ]; do out="$out$(cat $SD/br$i)|"; i=$((i+1)); done
		echo "$out"; }
	brs_is() { [ "$(brs)" = "$1" ] && ok "$2" || bad "$2 ($(brs))"; }
	C="$SY/c\\040d=rr"
	check "the si= id names a folder in /sys/fs/aufs" test -n "$si" -a -d $SD
	brs_is "$SY/w=rw|$SY/a=rr|$SY/b=ro|" \
		"br0..brN list the mount's branches as absolute paths and modes"
	$M aufs aufs $SY/u "add=1:$SY/c d=rr" 32 || bad "precondition: sysfs add"
	brs_is "$SY/w=rw|$C|$SY/a=rr|$SY/b=ro|" \
		"an added branch shows as br1, with a space escaped"
	$M aufs aufs $SY/u "add=1:$SY/a=ro" 32
	brs_is "$SY/w=rw|$C|$SY/a=rr|$SY/b=ro|" \
		"re-adding a present branch leaves the list alone"
	$M none $SY/b $SY/b2 "" 8192 || bad "precondition: move a branch's mount"
	brs_is "$SY/w=rw|$C|$SY/a=rr|$SY/b2=ro|" \
		"a moved branch mount shows its new path"
	checkfail "a branch's mount cannot be unmounted while in use" \
		$M -u $SY/b2
	$M aufs aufs $SY/u "del=$SY/a" 32 || bad "precondition: sysfs del"
	brs_is "$SY/w=rw|$C|$SY/b2=ro|" \
		"a removed branch leaves the list and the rest move up"
	checkfail "no br file past the last branch" test -e $SD/br3
	$M aufs aufs $SY/u "del=$SY/c d" 32
	$M aufs aufs $SY/u "del=$SY/b2" 32
	brs_is "$SY/w=rw|" "only br0 is left with no lower branch"
	si2=$(si_of $U)
	[ -n "$si2" ] && [ "$si2" != "$si" ] && [ -r /sys/fs/aufs/si_$si2/br0 ] \
		&& ok "each mount has its own si folder" \
		|| bad "each mount has its own si folder"
	$M -u $SY/u
	checkfail "umount removes the si folder" test -e $SD
	for d in $SY/w $SY/a $SY/b2 "$SY/c d"; do $M -u "$d"; done
	mkdir -p $SY/w2 $SY/run $SY/run2 $SY/u2
	$M tmpfs tmpfs $SY/w2; $M tmpfs tmpfs $SY/run
	mkdir $SY/run/l; $M tmpfs tmpfs $SY/run/l
	$M aufs aufs $SY/u2 "br:$SY/w2=rw:$SY/run/l=ro" \
		|| bad "precondition: sysfs detach union mount"
	SD=/sys/fs/aufs/si_$(si_of $SY/u2)
	$M none $SY/run $SY/run2 "" 20480 && $M -l $SY/run \
		|| bad "precondition: copy and detach a branch's mount"
	checkfail "a branch whose mount was detached is not shown as /" \
		cat $SD/br1
	mkdir $SY/run/l
	checkfail "a detached branch is not shown at a path now holding another folder" \
		cat $SD/br1
	rmdir $SY/run/l
	$M none $SY/run2 $SY/run "" 20480 \
		|| bad "precondition: copy the branch's mount back"
	[ "$(cat $SD/br1)" = "$SY/run/l=ro" ] \
		&& ok "a detached branch shows its path again once a copy is there" \
		|| bad "a detached branch shows its path again once a copy is there"
	$M -u $SY/u2
	for d in $SY/run/l $SY/run $SY/run2/l $SY/run2 $SY/w2; do $M -u $d; done

	echo "=== 40. renameat2 RENAME_EXCHANGE ==="
	X=/mnt/xchg
	mkdir -p $X/w $X/l $X/u
	$M tmpfs tmpfs $X/w; $M tmpfs tmpfs $X/l
	mkdir -p $X/l/merged $X/w/merged $X/l/hidden
	echo secret > $X/l/hidden/secret
	echo upper > $X/w/hidden
	echo la > $X/l/la; echo lb > $X/l/lb; echo lc > $X/l/lc
	echo hl > $X/l/h1; ln $X/l/h1 $X/l/h2
	mkdir $X/l/ca $X/l/cb; echo old > $X/l/ca/old; echo old > $X/l/cb/old
	$M aufs aufs $X/u "br:$X/w=rw:$X/l=ro" || bad "precondition: exchange mount"
	xchg() { python3 -c 'import ctypes,os,sys
libc = ctypes.CDLL(None, use_errno=True)
r = libc.renameat2(-100, os.fsencode(sys.argv[1]), -100, os.fsencode(sys.argv[2]), 2)
sys.exit(ctypes.get_errno() if r else 0)' "$X/u/$1" "$X/u/$2"; }
	mkdir -p $X/u/stage/tree
	echo payload > $X/u/stage/tree/file
	echo archive > $X/u/module
	ln $X/u/module $X/u/link
	ino=$(stat -c %i $X/u/module)
	xchg module stage/tree && grep -qx payload $X/u/module/file &&
		grep -qx archive $X/u/stage/tree &&
		[ $X/u/stage/tree -ef $X/u/link ] &&
		[ "$(stat -c %i $X/u/stage/tree)" = "$ino" ] &&
		[ ! -e $X/w/.wh.module ] && [ ! -e $X/w/stage/.wh.tree ] \
		&& ok "exchange swaps a file and a non-empty folder in different folders" \
		|| bad "exchange swaps a file and a non-empty folder in different folders"
	xchg module stage/tree && grep -qx archive $X/u/module &&
		grep -qx payload $X/u/stage/tree/file && [ $X/u/module -ef $X/u/link ] \
		&& ok "a second exchange swaps them back" \
		|| bad "a second exchange swaps them back"
	xchg la lb && grep -qx lb $X/u/la && grep -qx la $X/u/lb &&
		grep -qx la $X/l/la && grep -qx lb $X/l/lb \
		&& ok "exchange of two lower files copies both up and swaps them" \
		|| bad "exchange of two lower files copies both up and swaps them"
	xchg merged lc; [ $? = 18 ] && [ ! -e $X/w/lc ] && [ -d $X/u/merged ] \
		&& ok "exchange with a merged folder fails with EXDEV and copies nothing" \
		|| bad "exchange with a merged folder fails with EXDEV and copies nothing"
	mkdir $X/u/pkg; echo p > $X/u/pkg/p
	xchg pkg hidden && grep -qx upper $X/u/pkg && [ -f $X/u/hidden/p ] &&
		[ ! -e $X/u/hidden/secret ] && drop_caches &&
		[ ! -e $X/u/hidden/secret ] && [ "$(ls $X/u/hidden)" = p ] \
		&& ok "a folder swapped onto a name hiding a lower folder does not merge with it" \
		|| bad "a folder swapped onto a name hiding a lower folder does not merge with it"
	echo more >> $X/u/h1; echo other > $X/u/o
	xchg h2 o && grep -qx other $X/u/h2 && [ "$(cat $X/u/o)" = "hl
more" ] && [ $X/u/o -ef $X/u/h1 ] \
		&& ok "exchange of a name whose hard-linked sibling was copied up" \
		|| bad "exchange of a name whose hard-linked sibling was copied up"
	rm -r $X/u/ca $X/u/cb; mkdir $X/u/ca $X/u/cb
	echo A > $X/u/ca/m; echo B > $X/u/cb/m
	xchg ca cb && grep -qx B $X/u/ca/m && grep -qx A $X/u/cb/m &&
		[ ! -e $X/u/ca/old ] && [ ! -e $X/u/cb/old ] \
		&& ok "exchange of two folders that each hide a lower folder" \
		|| bad "exchange of two folders that each hide a lower folder"
	$M -u $X/u; $M -u $X/l; $M -u $X/w

	# A miscount here means a check was added/removed without updating
	# TOTAL - fail loudly so the "N/TOTAL" numbering stays honest.
	if [ "$N" != "$TOTAL" ]; then
		echo "TEST-FAIL: ran $N checks but TOTAL=$TOTAL (update TOTAL)"
		FAIL=$((FAIL+1))
	fi

	echo "==================================================="
	echo "FAIL=$FAIL"
	echo "PASS=$PASS"
	dmesg | grep -iE "BUG|WARN|lockdep|suspicious|circular|use-after-free|KASAN|sleeping function" | head -25
	echo "TESTS-COMPLETE"
	$M -o
	sleep 30
}

# HOST SIDE
aufsng_write_helper() {
	cat > "$1" <<'EOF'
/* mount/umount/poweroff helper for the UML test guest (see run-tests.sh) */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	if (argc >= 2 && !strcmp(argv[1], "-o")) {	/* poweroff */
		sync();
		reboot(RB_POWER_OFF);
		perror("reboot");
		return 1;
	}
	if (argc >= 3 && (!strcmp(argv[1], "-u") || !strcmp(argv[1], "-l"))) {
		if (umount2(argv[2], argv[1][1] == 'l' ? MNT_DETACH : 0)) {
			perror("umount");
			return 1;
		}
		return 0;
	}
	/* mnt TYPE SRC TGT [DATA] [FLAGS] */
	if (argc < 4) {
		fprintf(stderr, "usage: mnt TYPE SRC TGT [DATA] [FLAGS] | mnt -u TGT | mnt -l TGT | mnt -o\n");
		return 2;
	}
	{
		const char *data = (argc > 4 && argv[4][0]) ? argv[4] : NULL;
		unsigned long flags = argc > 5 ? strtoul(argv[5], NULL, 0) : 0;

		if (mount(argv[2], argv[3], argv[1], flags, data)) {
			perror("mount");
			return 1;
		}
	}
	return 0;
}
EOF
}

# Download and extract the latest stable kernel from kernel.org into
# $1, echoing the resulting tree path on stdout (all progress goes to
# stderr).  Used only when no local linux-*/ tree is found.
aufsng_fetch_kernel() {
	local dest=$1 tool latest major url tarball

	if command -v curl >/dev/null 2>&1; then tool=curl
	elif command -v wget >/dev/null 2>&1; then tool=wget
	else
		echo "run-tests: no kernel tree found, and neither curl nor wget is installed to download one" >&2
		echo "run-tests: install one, or set KERNEL_SRC=/path/to/linux" >&2
		return 1
	fi

	# the current stable version, straight from kernel.org's banner
	if [ "$tool" = curl ]; then
		latest=$(curl -fsSL https://www.kernel.org/finger_banner)
	else
		latest=$(wget -qO- https://www.kernel.org/finger_banner)
	fi
	latest=$(printf '%s\n' "$latest" | \
		 sed -n 's/^The latest stable version of the Linux kernel is:[[:space:]]*//p' | \
		 head -1 | tr -d '[:space:]')
	if [ -z "$latest" ]; then
		echo "run-tests: could not determine the latest stable kernel from kernel.org" >&2
		return 1
	fi

	if [ -f "$dest/linux-$latest/Makefile" ]; then	# already downloaded
		printf '%s\n' "$dest/linux-$latest"
		return 0
	fi

	major=${latest%%.*}
	url="https://cdn.kernel.org/pub/linux/kernel/v$major.x/linux-$latest.tar.xz"
	tarball="$dest/linux-$latest.tar.xz"

	echo "run-tests: no local kernel tree; downloading Linux $latest from kernel.org..." >&2
	if [ "$tool" = curl ]; then
		curl -fL --progress-bar -o "$tarball" "$url" >&2
	else
		wget -O "$tarball" "$url" >&2
	fi || { echo "run-tests: download failed: $url" >&2; rm -f "$tarball"; return 1; }

	echo "run-tests: extracting linux-$latest.tar.xz..." >&2
	if ! tar -C "$dest" -xf "$tarball"; then
		echo "run-tests: extraction failed (need tar with xz support)" >&2
		rm -f "$tarball"
		return 1
	fi
	rm -f "$tarball"

	if [ ! -f "$dest/linux-$latest/Makefile" ]; then
		echo "run-tests: downloaded kernel tree looks incomplete" >&2
		return 1
	fi
	printf '%s\n' "$dest/linux-$latest"
}

host_main() {
	local self here repo JOBS TIMEOUT KDIR work log fails warnpat status base d f lock

	self=$(readlink -f "$0")
	here=$(dirname "$self")
	repo=$(dirname "$here")
	JOBS=${JOBS:-$(nproc)}
	TIMEOUT=${TIMEOUT:-300}

	KDIR=${KERNEL_SRC:-}
	if [ -z "$KDIR" ]; then
		# look in tests/ first, then the aufs-ng folder above it;
		# within each, newest by VERSION - a plain glob is lexical,
		# so linux-7.9 would otherwise outrank linux-7.10
		for base in "$here" "$repo"; do
			while IFS= read -r d; do
				[ -f "${d}Makefile" ] && [ -d "${d}fs" ] || continue
				KDIR=${d%/}
				break
			done < <(printf '%s\n' "$base"/linux-*/ | sort -Vr)
			[ -n "$KDIR" ] && break
		done
	fi
	if [ -z "$KDIR" ]; then
		# nothing local: fetch the latest stable kernel into the
		# aufs-ng folder (gitignored as /linux-*/)
		KDIR=$(aufsng_fetch_kernel "$repo") || exit 1
	fi
	if [ ! -f "$KDIR/Makefile" ]; then
		echo "run-tests: no kernel source tree at '$KDIR'" >&2
		exit 2
	fi
	echo "run-tests: kernel tree: $KDIR"

	# One run per tree: cp/sed/config/make/boot on a shared tree
	# interleave destructively, and the grep||sed integration guards
	# below are not atomic (two racing runs would both insert).
	lock="$KDIR/.aufsng-run-tests.lock"
	if ! mkdir "$lock" 2>/dev/null; then
		echo "run-tests: another instance is using $KDIR (if stale: rmdir '$lock')" >&2
		exit 2
	fi
	# Checked: with an empty $work every path below resolves against /,
	# and the script would write /mnt.c, /mnt and /run-tests.sh
	work=$(mktemp -d) || { rmdir "$lock" 2>/dev/null; exit 2; }
	trap 'rm -rf "$work"; rmdir "$lock" 2>/dev/null' EXIT

	# 1. Wire aufs-ng into the tree (idempotent; the README's documented
	#    integration, with the overlayfs entries as anchors).  The copy
	#    is content-guarded: a plain cp would refresh every mtime and
	#    force kbuild to rebuild all objects + relink the UML binary on
	#    every run, even with no source change.
	mkdir -p "$KDIR/fs/aufs-ng"
	for f in "$repo"/*.c "$repo"/*.h "$repo"/Kconfig "$repo"/Makefile; do
		cmp -s "$f" "$KDIR/fs/aufs-ng/${f##*/}" 2>/dev/null ||
			cp "$f" "$KDIR/fs/aufs-ng/" || exit
	done
	grep -q 'fs/aufs-ng/Kconfig' "$KDIR/fs/Kconfig" ||
		sed -i '/source "fs\/overlayfs\/Kconfig"/a source "fs/aufs-ng/Kconfig"' "$KDIR/fs/Kconfig"
	grep -q 'aufs-ng/' "$KDIR/fs/Makefile" ||
		sed -i '/obj-\$(CONFIG_OVERLAY_FS)\s*+= overlayfs\//a obj-$(CONFIG_AUFSNG_FS)\t+= aufs-ng/' "$KDIR/fs/Makefile"
	if ! grep -q 'fs/aufs-ng/Kconfig' "$KDIR/fs/Kconfig" ||
	   ! grep -q 'aufs-ng/' "$KDIR/fs/Makefile"; then
		echo "run-tests: could not wire aufs-ng into $KDIR (the overlayfs" >&2
		echo "run-tests: anchor lines in fs/Kconfig / fs/Makefile were not found;" >&2
		echo "run-tests: integrate manually as the top-level README describes)" >&2
		exit 1
	fi

	# 2. Configure for ARCH=um with aufs-ng and the debug instrumentation
	#    the suite relies on (lockdep also implies PROVE_RCU).  A UML
	#    config with aufs-ng enabled is reused so repeated runs are
	#    incremental; a UML config without it (an interrupted earlier
	#    run) is re-generated in place.  A FOREIGN .config is never
	#    touched - wiping a caller's kernel tree is not this script's
	#    call.
	if [ -f "$KDIR/.config" ] && ! grep -qs '^CONFIG_UML=y' "$KDIR/.config"; then
		echo "run-tests: $KDIR has a non-UML .config; refusing to touch it." >&2
		echo "run-tests: point KERNEL_SRC at another tree, or clean this one" >&2
		echo "run-tests: yourself (make mrproper) if you really mean it." >&2
		exit 2
	fi
	if ! grep -qs '^CONFIG_AUFSNG_FS=y' "$KDIR/.config"; then
		# no .config, but possibly build state from another ARCH:
		# mrproper is safe here - there is no config to lose
		[ -f "$KDIR/.config" ] ||
			make -C "$KDIR" mrproper >/dev/null || exit
		make -C "$KDIR" ARCH=um defconfig >/dev/null || exit
		"$KDIR/scripts/config" --file "$KDIR/.config" \
			--enable AUFSNG_FS \
			--enable TMPFS \
			--enable PROVE_LOCKING \
			--enable DEBUG_ATOMIC_SLEEP || exit
	fi
	# Outside the block above on purpose: it is skipped for a tree an
	# earlier run already configured, and TMPFS_XATTR defaults to n -
	# without it the tmpfs branches cannot hold the copy-up marker and
	# the identity checks fail for a reason that is not aufs-ng's.
	"$KDIR/scripts/config" --file "$KDIR/.config" \
		--enable TMPFS_XATTR \
		--enable TMPFS_POSIX_ACL \
		--enable UNICODE || exit
	for t in python3 getfattr setfattr setfacl getfacl truncate fallocate setpriv chattr; do
		command -v "$t" >/dev/null && continue
		echo "run-tests: the guest runs on this host's root (hostfs) and" >&2
		echo "run-tests: needs $t for some checks." >&2
		echo "run-tests: install python3, attr, acl, util-linux and e2fsprogs." >&2
		exit 1
	done
	make -C "$KDIR" ARCH=um olddefconfig >/dev/null || exit
	# The integration must have taken effect: otherwise olddefconfig
	# silently drops the unknown symbol, the kernel builds WITHOUT
	# aufs-ng, and every check fails with a generic mount error.
	if ! grep -qs '^CONFIG_AUFSNG_FS=y' "$KDIR/.config"; then
		echo "run-tests: CONFIG_AUFSNG_FS did not survive configuration -" >&2
		echo "run-tests: aufs-ng is not wired into $KDIR correctly" >&2
		exit 1
	fi

	echo "run-tests: building UML kernel (-j$JOBS)..."
	make -C "$KDIR" ARCH=um -j"$JOBS" >"$work/build.log" 2>&1 || {
		echo "run-tests: kernel build FAILED; last lines:" >&2
		tail -25 "$work/build.log" >&2
		exit 1
	}

	# 3. Stage the guest pieces side by side: this very script (so it
	#    re-runs as the guest via the dispatch below) and the compiled
	#    helper it locates through its own dirname.
	aufsng_write_helper "$work/mnt.c"
	gcc -O2 -o "$work/mnt" "$work/mnt.c" || exit
	cp "$self" "$work/run-tests.sh"
	chmod +x "$work/run-tests.sh"

	# 4. Boot the guest with this script as init and the sentinel set,
	#    so the dispatch takes the guest path.  The full console is
	#    captured to a log for judging, while the live view is filtered
	#    to just the section headers, per-check progress, and summary.
	# panic_on_warn turns ANY kernel warning into a guest death (no
	# TESTS-COMPLETE -> run fails), catching warning formats the
	# warnpat grep below could miss; panic=-1 makes the dead guest
	# exit immediately instead of hanging until the timeout.
	log="$work/guest.log"
	echo "run-tests: booting UML guest (timeout ${TIMEOUT}s)..."
	timeout -k 5 "$TIMEOUT" "$KDIR/linux" mem=1024M rootfstype=hostfs rw \
		panic_on_warn=1 panic=-1 \
		init="$work/run-tests.sh" AUFSNG_TEST_GUEST=1 2>&1 \
		| tee "$log" \
		| grep --line-buffered -E '^===|^[0-9]+/[0-9]+ |^PASS=|^FAIL='

	# 5. Judge: the suite must have completed, with zero failures and a
	#    kernel log free of lockdep/RCU/BUG findings.
	status=0
	if ! grep -q "TESTS-COMPLETE" "$log"; then
		echo "run-tests: suite did NOT run to completion; last lines:" >&2
		tail -30 "$log" >&2
		status=1
	fi
	fails=$(grep -c "^TEST-FAIL:" "$log")
	if [ "${fails:-1}" != 0 ]; then
		echo "run-tests: ${fails:-?} check(s) FAILED:" >&2
		grep "^TEST-FAIL:" "$log" | sed 's/^/  /' >&2
		status=1
	fi
	warnpat='possible (recursive|circular) locking|\*\*\* DEADLOCK|BUG:|use-after-free|sleeping function called|suspicious RCU usage|WARNING: .* at .*\.c'
	if grep -qE "$warnpat" "$log"; then
		echo "run-tests: kernel log contains debug findings:" >&2
		grep -E "$warnpat" "$log" | head -10 >&2
		status=1
	fi

	if [ "$status" = 0 ]; then
		printf 'RESULT: \033[1;32mSUCCESS\033[0m\n'
	else
		cp "$log" "$repo/tests-guest.log" 2>/dev/null &&
			echo "run-tests: full guest log kept at tests-guest.log" >&2
		printf 'RESULT: \033[1;31mFAILURE\033[0m\n'
	fi
	exit $status
}

# DISPATCH - guest side only when the UML boot line set the sentinel
if [ -n "${AUFSNG_TEST_GUEST:-}" ]; then
	guest_main
else
	host_main "$@"
fi
