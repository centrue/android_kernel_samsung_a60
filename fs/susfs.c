#include <linux/version.h>
#include <linux/cred.h>
#include <linux/fs.h>
#include <linux/slab.h>
#include <linux/seq_file.h>
#include <linux/printk.h>
#include <linux/namei.h>
#include <linux/list.h>
#include <linux/init_task.h>
#include <linux/mutex.h>
#include <linux/spinlock.h>
#include <linux/rcupdate.h>
#include <linux/stat.h>
#include <linux/uaccess.h>
#include <linux/version.h>
#include <linux/fdtable.h>
#include <linux/statfs.h>
#include <linux/susfs.h>
#include "mount.h"
#include "fuse/fuse_i.h"

static spinlock_t susfs_spin_lock;

extern bool susfs_is_current_ksu_domain(void);
#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT
extern int ksu_try_umount(const char *mnt, bool check_mnt, int flags);
#endif

#ifdef CONFIG_KSU_SUSFS_ENABLE_LOG
bool susfs_is_log_enabled __read_mostly = true;
#define SUSFS_LOGI(fmt, ...) if (susfs_is_log_enabled) pr_info("susfs:[%u][%d][%s] " fmt, current_uid().val, current->pid, __func__, ##__VA_ARGS__)
#define SUSFS_LOGE(fmt, ...) if (susfs_is_log_enabled) pr_err("susfs:[%u][%d][%s]" fmt, current_uid().val, current->pid, __func__, ##__VA_ARGS__)
#else
#define SUSFS_LOGI(fmt, ...) 
#define SUSFS_LOGE(fmt, ...) 
#endif

#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT
static atomic_t susfs_auto_bind_marker_logged = ATOMIC_INIT(0);
static atomic_t susfs_auto_default_marker_logged = ATOMIC_INIT(0);
static atomic_t susfs_auto_try_marker_logged = ATOMIC_INIT(0);

/* A missing marker enables the feature.  Failed lookups are intentionally
 * treated as missing so a not-yet-mounted /data cannot stop boot. */
static bool susfs_auto_marker_present(const char *marker, atomic_t *logged,
		const char *feature)
{
	struct path marker_path;
	int err;

	err = kern_path(marker, LOOKUP_FOLLOW, &marker_path);
	if (!err) {
		path_put(&marker_path);
		if (atomic_cmpxchg(logged, 0, 1) == 0)
			SUSFS_LOGI("SUSFS[%s] marker present; automatic handling disabled\n",
				feature);
		return true;
	}

	if (atomic_cmpxchg(logged, 0, 1) == 0)
		SUSFS_LOGI("SUSFS[%s] marker lookup failed (%d); automatic handling enabled\n",
			feature, err);
	return false;
}
#endif

#ifdef CONFIG_KSU_SUSFS
static void susfs_extra_workfn(struct work_struct *work);
#endif

#ifdef CONFIG_KSU_SUSFS_SUS_PATH
static void susfs_run_sus_path_loop(void);
#endif

/* sus_path */
#ifdef CONFIG_KSU_SUSFS_SUS_PATH
static DEFINE_MUTEX(susfs_mutex_lock_sus_path);
static LIST_HEAD(LH_SUS_PATH_LOOP);

static int susfs_mark_sus_path_inode(const char *target_pathname)
{
	struct path path;
	struct inode *inode;
	struct fuse_inode *fi;
	int err;

	err = kern_path(target_pathname, LOOKUP_FOLLOW, &path);
	if (err) {
		SUSFS_LOGE("failed opening path '%s': %d\n", target_pathname, err);
		return err;
	}

	inode = d_backing_inode(path.dentry);
	if (!inode || !inode->i_mapping) {
		err = -ENOENT;
		goto out;
	}

	if (inode->i_sb->s_magic == FUSE_SUPER_MAGIC) {
		fi = get_fuse_inode(inode);
		if (!fi || !fi->inode.i_mapping) {
			err = -ENOENT;
			goto out;
		}
		set_bit(AS_FLAGS_SUS_PATH, &fi->inode.i_state);
	}
	set_bit(AS_FLAGS_SUS_PATH, &inode->i_state);
	SUSFS_LOGI("flagged SUS_PATH '%s' ino=%lu\n", target_pathname,
			inode->i_ino);
	err = 0;
out:
	path_put(&path);
	return err;
}

void susfs_add_sus_path(void __user **user_info)
{
	struct st_susfs_sus_path info = { 0 };

	if (copy_from_user(&info,
			(struct st_susfs_sus_path __user *)*user_info, sizeof(info))) {
		info.err = -EFAULT;
		goto out;
	}
	info.target_pathname[SUSFS_MAX_LEN_PATHNAME - 1] = '\0';
	if (!info.target_pathname[0]) {
		info.err = -EINVAL;
		goto out;
	}
	info.err = susfs_mark_sus_path_inode(info.target_pathname);
out:
	if (copy_to_user(&((struct st_susfs_sus_path __user *)*user_info)->err,
			&info.err, sizeof(info.err)))
		info.err = -EFAULT;
	SUSFS_LOGI("CMD_SUSFS_ADD_SUS_PATH -> ret: %d\n", info.err);
}

void susfs_add_sus_path_loop(void __user **user_info)
{
	struct st_susfs_sus_path info = { 0 };
	struct st_susfs_sus_path_list *entry;

	if (copy_from_user(&info,
			(struct st_susfs_sus_path __user *)*user_info, sizeof(info))) {
		info.err = -EFAULT;
		goto out;
	}
	info.target_pathname[SUSFS_MAX_LEN_PATHNAME - 1] = '\0';
	if (!info.target_pathname[0]) {
		info.err = -EINVAL;
		goto out;
	}
	entry = kzalloc(sizeof(*entry), GFP_KERNEL);
	if (!entry) {
		info.err = -ENOMEM;
		goto out;
	}
	strncpy(entry->target_pathname, info.target_pathname,
			SUSFS_MAX_LEN_PATHNAME - 1);
	strncpy(entry->info.target_pathname, info.target_pathname,
			SUSFS_MAX_LEN_PATHNAME - 1);
	INIT_LIST_HEAD(&entry->list);
	mutex_lock(&susfs_mutex_lock_sus_path);
	list_add_tail(&entry->list, &LH_SUS_PATH_LOOP);
	mutex_unlock(&susfs_mutex_lock_sus_path);
	info.err = 0;
out:
	if (copy_to_user(&((struct st_susfs_sus_path __user *)*user_info)->err,
			&info.err, sizeof(info.err)))
		info.err = -EFAULT;
	SUSFS_LOGI("CMD_SUSFS_ADD_SUS_PATH_LOOP -> ret: %d\n", info.err);
}

static void susfs_run_sus_path_loop(void)
{
	struct st_susfs_sus_path_list *entry;

	mutex_lock(&susfs_mutex_lock_sus_path);
	list_for_each_entry(entry, &LH_SUS_PATH_LOOP, list)
		susfs_mark_sus_path_inode(entry->target_pathname);
	mutex_unlock(&susfs_mutex_lock_sus_path);
}

bool susfs_is_inode_sus_path(struct inode *inode)
{
	struct fuse_inode *fi;
	struct inode *check_inode = inode;

	if (!susfs_is_current_proc_umounted_app() || !inode || !inode->i_mapping)
		return false;
	if (inode->i_sb->s_magic == FUSE_SUPER_MAGIC) {
		fi = get_fuse_inode(inode);
		if (!fi || !fi->inode.i_mapping)
			return false;
		check_inode = &fi->inode;
	}
	return test_bit(AS_FLAGS_SUS_PATH, &check_inode->i_state) &&
		current_uid().val != check_inode->i_uid.val;
}

int susfs_get_data_path(struct path *path)
{
	return kern_path("/data", LOOKUP_FOLLOW, path);
}
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_PATH

/* sus_mount */
#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT
static LIST_HEAD(LH_SUS_MOUNT);
static void susfs_update_sus_mount_inode(char *target_pathname) {
	struct mount *mnt = NULL;
	struct path p;
	struct inode *inode = NULL;
	int err = 0;

	err = kern_path(target_pathname, LOOKUP_FOLLOW, &p);
	if (err) {
		SUSFS_LOGE("Failed opening file '%s'\n", target_pathname);
		return;
	}

	/* It is important to check if the mount has a legit peer group id, if so we cannot add them to sus_mount,
	 * since there are chances that the mount is a legit mountpoint, and it can be misued by other susfs functions in future.
	 * And by doing this it won't affect the sus_mount check as other susfs functions check by mnt->mnt_id
	 * instead of INODE_STATE_SUS_MOUNT.
	 */
	mnt = real_mount(p.mnt);
	if (mnt->mnt_group_id > 0 && // 0 means no peer group
		mnt->mnt_group_id < DEFAULT_SUS_MNT_GROUP_ID) {
		SUSFS_LOGE("skip setting SUS_MOUNT inode state for path '%s' since its source mount has a legit peer group id\n", target_pathname);
		return;
	}

	inode = d_inode(p.dentry);
	if (!inode) {
		path_put(&p);
		SUSFS_LOGE("inode is NULL\n");
		return;
	}

	if (!(inode->i_state & INODE_STATE_SUS_MOUNT)) {
		spin_lock(&inode->i_lock);
		inode->i_state |= INODE_STATE_SUS_MOUNT;
		spin_unlock(&inode->i_lock);
	}
	path_put(&p);
}

int susfs_add_sus_mount(struct st_susfs_sus_mount* __user user_info) {
	struct st_susfs_sus_mount_list *cursor = NULL, *temp = NULL;
	struct st_susfs_sus_mount_list *new_list = NULL;
	struct st_susfs_sus_mount info;

	if (copy_from_user(&info, user_info, sizeof(info))) {
		SUSFS_LOGE("failed copying from userspace\n");
		return 1;
	}

#if defined(__ARCH_WANT_STAT64) || defined(__ARCH_WANT_COMPAT_STAT64)
#ifdef CONFIG_MIPS
	info.target_dev = new_decode_dev(info.target_dev);
#else
	info.target_dev = huge_decode_dev(info.target_dev);
#endif /* CONFIG_MIPS */
#else
	info.target_dev = old_decode_dev(info.target_dev);
#endif /* defined(__ARCH_WANT_STAT64) || defined(__ARCH_WANT_COMPAT_STAT64) */

	list_for_each_entry_safe(cursor, temp, &LH_SUS_MOUNT, list) {
		if (unlikely(!strcmp(cursor->info.target_pathname, info.target_pathname))) {
			spin_lock(&susfs_spin_lock);
			memcpy(&cursor->info, &info, sizeof(info));
			susfs_update_sus_mount_inode(cursor->info.target_pathname);
			SUSFS_LOGI("target_pathname: '%s', target_dev: '%lu', is successfully updated to LH_SUS_MOUNT\n",
						cursor->info.target_pathname, cursor->info.target_dev);
			spin_unlock(&susfs_spin_lock);
			return 0;
		}
	}

	new_list = kmalloc(sizeof(struct st_susfs_sus_mount_list), GFP_KERNEL);
	if (!new_list) {
		SUSFS_LOGE("no enough memory\n");
		return 1;
	}

	memcpy(&new_list->info, &info, sizeof(info));
	susfs_update_sus_mount_inode(new_list->info.target_pathname);

	INIT_LIST_HEAD(&new_list->list);
	spin_lock(&susfs_spin_lock);
	list_add_tail(&new_list->list, &LH_SUS_MOUNT);
	SUSFS_LOGI("target_pathname: '%s', target_dev: '%lu', is successfully added to LH_SUS_MOUNT\n",
				new_list->info.target_pathname, new_list->info.target_dev);
	spin_unlock(&susfs_spin_lock);
	return 0;
}

#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT
int susfs_auto_add_sus_bind_mount(const char *pathname, struct path *path_target) {
	struct mount *mnt;
	struct inode *inode;

	if (susfs_auto_marker_present(DATA_ADB_NO_AUTO_ADD_SUS_BIND_MOUNT,
			&susfs_auto_bind_marker_logged, "auto_bind"))
		return 0;

	mnt = real_mount(path_target->mnt);
	if (mnt->mnt_group_id > 0 && // 0 means no peer group
		mnt->mnt_group_id < DEFAULT_SUS_MNT_GROUP_ID) {
		SUSFS_LOGE("skip setting SUS_MOUNT inode state for path '%s' since its source mount has a legit peer group id\n", pathname);
		// return 0 here as we still want it to be added to try_umount list
		return 0;
	}
	inode = path_target->dentry->d_inode;
	if (!inode) return 1;
	if (!(inode->i_state & INODE_STATE_SUS_MOUNT)) {
		spin_lock(&inode->i_lock);
		inode->i_state |= INODE_STATE_SUS_MOUNT;
		spin_unlock(&inode->i_lock);
		SUSFS_LOGI("SUSFS[mount] SUSFS[auto_bind] set inode state for source bind mount path '%s'\n",
			pathname);
	}
	return 0;
}
#endif // #ifdef CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT

#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT
void susfs_auto_add_sus_ksu_default_mount(const char __user *to_pathname) {
	char *pathname = NULL;
	struct path path;
	struct inode *inode;

	if (susfs_auto_marker_present(DATA_ADB_NO_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT,
			&susfs_auto_default_marker_logged, "auto_default_mount"))
		return;

	pathname = kmalloc(SUSFS_MAX_LEN_PATHNAME, GFP_KERNEL);
	if (!pathname) {
		SUSFS_LOGE("no enough memory\n");
		return;
	}
	// Here we need to re-retrieve the struct path as we want the new struct path, not the old one
	if (strncpy_from_user(pathname, to_pathname, SUSFS_MAX_LEN_PATHNAME-1) < 0) {
		SUSFS_LOGE("strncpy_from_user()\n");
		goto out_free_pathname;
		return;
	}
	if ((!strncmp(pathname, "/data/adb/modules", 17) ||
		 !strncmp(pathname, "/debug_ramdisk", 14) ||
		 !strncmp(pathname, "/system", 7) ||
		 !strncmp(pathname, "/system_ext", 11) ||
		 !strncmp(pathname, "/vendor", 7) ||
		 !strncmp(pathname, "/product", 8) ||
		 !strncmp(pathname, "/odm", 4)) &&
		 !kern_path(pathname, LOOKUP_FOLLOW, &path)) {
		goto set_inode_sus_mount;
	}
	goto out_free_pathname;
set_inode_sus_mount:
	inode = path.dentry->d_inode;
	if (!inode) {
		goto out_path_put;
		return;
	}
	if (!(inode->i_state & INODE_STATE_SUS_MOUNT)) {
		spin_lock(&inode->i_lock);
		inode->i_state |= INODE_STATE_SUS_MOUNT;
		spin_unlock(&inode->i_lock);
		SUSFS_LOGI("SUSFS[mount] SUSFS[auto_default_mount] set inode state for default KSU mount path '%s'\n",
			pathname);
	}
out_path_put:
	path_put(&path);
out_free_pathname:
	kfree(pathname);
}
#endif // #ifdef CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT

/* sus_kstat */
#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
static DEFINE_MUTEX(susfs_mutex_lock_sus_kstat);
static DEFINE_HASHTABLE(SUS_KSTAT_HLIST, 10);

static int susfs_kstat_reply(void __user *user_info,
		struct st_susfs_sus_kstat *info, int err)
{
	info->err = err;
	if (copy_to_user(user_info, info, sizeof(*info)))
		return -EFAULT;
	return err;
}

static int susfs_update_sus_kstat_inode(char *target_pathname,
		struct st_susfs_sus_kstat_hlist *entry) {
	struct path p;
	struct inode *inode = NULL;
	struct fuse_inode *fi = NULL;
	int err = 0;

	err = kern_path(target_pathname, LOOKUP_FOLLOW, &p);
	if (err) {
		SUSFS_LOGE("Failed opening file '%s'\n", target_pathname);
		return 1;
	}

	// We don't allow path of which filesystem type is "tmpfs", because its inode->i_ino is starting from 1 again,
	// which will cause wrong comparison in function susfs_sus_ino_for_filldir64()
	if (strcmp(p.mnt->mnt_sb->s_type->name, "tmpfs") == 0) {
		SUSFS_LOGE("target_pathname: '%s' cannot be added since its filesystem is 'tmpfs'\n", target_pathname);
		path_put(&p);
		return 1;
	}

	inode = d_inode(p.dentry);
	if (!inode) {
		path_put(&p);
		SUSFS_LOGE("inode is NULL\n");
		return 1;
	}

	if (inode->i_sb->s_magic == FUSE_SUPER_MAGIC) {
		fi = get_fuse_inode(inode);
		if (!fi || !fi->inode.i_mapping) {
			path_put(&p);
			return -ENOENT;
		}
		set_bit(AS_FLAGS_SUS_KSTAT, &fi->inode.i_state);
		entry->target_dev = fi->inode.i_sb->s_dev;
		entry->is_fuse = true;
	} else {
		set_bit(AS_FLAGS_SUS_KSTAT, &inode->i_state);
		entry->target_dev = inode->i_sb->s_dev;
		entry->is_fuse = false;
	}
	path_put(&p);
	return 0;
}

int susfs_add_sus_kstat(void __user **arg) {
	struct st_susfs_sus_kstat info;
	void __user *user_info = *arg;
	struct st_susfs_sus_kstat_hlist *new_entry = NULL, *tmp_entry;
	struct hlist_node *tmp_node;
	int bkt;
	int err;
	bool replaced = false;

	if (copy_from_user(&info, user_info, sizeof(info))) {
		SUSFS_LOGE("failed copying from userspace\n");
		return -EFAULT;
	}

	info.target_pathname[SUSFS_MAX_LEN_PATHNAME - 1] = '\0';
	if (!info.target_pathname[0]) {
		SUSFS_LOGE("target_pathname is an empty string\n");
		return susfs_kstat_reply(user_info, &info, -EINVAL);
	}

	new_entry = kzalloc(sizeof(*new_entry), GFP_KERNEL);
	if (!new_entry) {
		SUSFS_LOGE("no enough memory\n");
		return susfs_kstat_reply(user_info, &info, -ENOMEM);
	}

#if defined(__ARCH_WANT_STAT64) || defined(__ARCH_WANT_COMPAT_STAT64)
#ifdef CONFIG_MIPS
	info.spoofed_dev = new_decode_dev(info.spoofed_dev);
#else
	info.spoofed_dev = huge_decode_dev(info.spoofed_dev);
#endif /* CONFIG_MIPS */
#else
	info.spoofed_dev = old_decode_dev(info.spoofed_dev);
#endif /* defined(__ARCH_WANT_STAT64) || defined(__ARCH_WANT_COMPAT_STAT64) */

	new_entry->target_ino = info.target_ino;
	memcpy(&new_entry->info, &info, sizeof(info));

	err = susfs_update_sus_kstat_inode(new_entry->info.target_pathname,
			new_entry);
	if (err) {
		kfree(new_entry);
		return susfs_kstat_reply(user_info, &info, err);
	}

	/* Replace an existing pathname only after the new entry is valid. */
	mutex_lock(&susfs_mutex_lock_sus_kstat);
	hash_for_each_safe(SUS_KSTAT_HLIST, bkt, tmp_node, tmp_entry, node) {
		if (!strcmp(tmp_entry->info.target_pathname, info.target_pathname)) {
			hash_del_rcu(&tmp_entry->node);
			replaced = true;
			break;
		}
	}
	hash_add_rcu(SUS_KSTAT_HLIST, &new_entry->node, info.target_ino);
	mutex_unlock(&susfs_mutex_lock_sus_kstat);
	if (replaced) {
		synchronize_rcu();
		kfree(tmp_entry);
	}
	SUSFS_LOGI("target_pathname: '%s' is successfully added to SUS_KSTAT_HLIST\n",
			info.target_pathname);
	return susfs_kstat_reply(user_info, &info, 0);
}

int susfs_update_sus_kstat(void __user **arg) {
	struct st_susfs_sus_kstat info;
	void __user *user_info = *arg;
	struct st_susfs_sus_kstat_hlist *new_entry = NULL, *tmp_entry;
	struct hlist_node *tmp_node;
	int bkt;
	int err = 0;

	if (copy_from_user(&info, user_info, sizeof(info))) {
		SUSFS_LOGE("failed copying from userspace\n");
		return -EFAULT;
	}

	info.target_pathname[SUSFS_MAX_LEN_PATHNAME - 1] = '\0';
	new_entry = kmalloc(sizeof(struct st_susfs_sus_kstat_hlist), GFP_KERNEL);
	if (!new_entry)
		return susfs_kstat_reply(user_info, &info, -ENOMEM);

	mutex_lock(&susfs_mutex_lock_sus_kstat);
	hash_for_each_safe(SUS_KSTAT_HLIST, bkt, tmp_node, tmp_entry, node) {
		if (!strcmp(tmp_entry->info.target_pathname, info.target_pathname)) {
			memcpy(&new_entry->info, &tmp_entry->info, sizeof(tmp_entry->info));
			new_entry->target_ino = info.target_ino;
			new_entry->target_dev = tmp_entry->target_dev;
			new_entry->is_fuse = tmp_entry->is_fuse;
			new_entry->info.target_ino = info.target_ino;
			if (info.flags & SUSFS_KSTAT_SIZE)
				new_entry->info.spoofed_size = info.spoofed_size;
			if (info.flags & SUSFS_KSTAT_BLOCKS)
				new_entry->info.spoofed_blocks = info.spoofed_blocks;
			err = susfs_update_sus_kstat_inode(new_entry->info.target_pathname,
					new_entry);
			if (err) {
				kfree(new_entry);
				mutex_unlock(&susfs_mutex_lock_sus_kstat);
				return susfs_kstat_reply(user_info, &info, err);
			}
			hash_del_rcu(&tmp_entry->node);
			hash_add_rcu(SUS_KSTAT_HLIST, &new_entry->node, info.target_ino);
			mutex_unlock(&susfs_mutex_lock_sus_kstat);
			synchronize_rcu();
			kfree(tmp_entry);
			return susfs_kstat_reply(user_info, &info, 0);
		}
	}
	mutex_unlock(&susfs_mutex_lock_sus_kstat);
	kfree(new_entry);
	err = -ENOENT;
	return susfs_kstat_reply(user_info, &info, err);
}

void susfs_sus_kstat_spoof_generic_fillattr(struct inode *inode,
		struct kstat *stat) {
	struct st_susfs_sus_kstat_hlist *entry;
	unsigned long ino = inode->i_ino;
	dev_t dev = inode->i_sb->s_dev;
	bool is_fuse = inode->i_sb->s_magic == FUSE_SUPER_MAGIC;

	rcu_read_lock();
	hash_for_each_possible_rcu(SUS_KSTAT_HLIST, entry, node, ino) {
		if (entry->target_ino == ino && entry->target_dev == dev &&
			entry->is_fuse == is_fuse) {
			int flags = entry->info.flags;

			if (flags & SUSFS_KSTAT_DEV)
				stat->dev = entry->info.spoofed_dev;
			if (flags & SUSFS_KSTAT_INO)
				stat->ino = entry->info.spoofed_ino;
			if (flags & SUSFS_KSTAT_NLINK)
				stat->nlink = entry->info.spoofed_nlink;
			if (flags & SUSFS_KSTAT_SIZE)
				stat->size = entry->info.spoofed_size;
			if (flags & SUSFS_KSTAT_ATIME_TV_SEC)
				stat->atime.tv_sec = entry->info.spoofed_atime_tv_sec;
			if (flags & SUSFS_KSTAT_ATIME_TV_NSEC)
				stat->atime.tv_nsec = entry->info.spoofed_atime_tv_nsec;
			if (flags & SUSFS_KSTAT_MTIME_TV_SEC)
				stat->mtime.tv_sec = entry->info.spoofed_mtime_tv_sec;
			if (flags & SUSFS_KSTAT_MTIME_TV_NSEC)
				stat->mtime.tv_nsec = entry->info.spoofed_mtime_tv_nsec;
			if (flags & SUSFS_KSTAT_CTIME_TV_SEC)
				stat->ctime.tv_sec = entry->info.spoofed_ctime_tv_sec;
			if (flags & SUSFS_KSTAT_CTIME_TV_NSEC)
				stat->ctime.tv_nsec = entry->info.spoofed_ctime_tv_nsec;
			if (flags & SUSFS_KSTAT_BLOCKS)
				stat->blocks = entry->info.spoofed_blocks;
			if (flags & SUSFS_KSTAT_BLKSIZE)
				stat->blksize = entry->info.spoofed_blksize;
			rcu_read_unlock();
			return;
		}
	}
	rcu_read_unlock();
}

void susfs_sus_kstat_spoof_show_map_vma(struct inode *inode,
		dev_t *out_dev, unsigned long *out_ino) {
	struct st_susfs_sus_kstat_hlist *entry;
	unsigned long ino = inode->i_ino;
	dev_t dev = inode->i_sb->s_dev;
	bool is_fuse = inode->i_sb->s_magic == FUSE_SUPER_MAGIC;

	rcu_read_lock();
	hash_for_each_possible_rcu(SUS_KSTAT_HLIST, entry, node, ino) {
		if (entry->target_ino == ino && entry->target_dev == dev &&
			entry->is_fuse == is_fuse) {
			*out_dev = entry->info.spoofed_dev;
			*out_ino = entry->info.spoofed_ino;
			rcu_read_unlock();
			return;
		}
	}
	rcu_read_unlock();
}
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_KSTAT

/* try_umount */
#ifdef CONFIG_KSU_SUSFS_TRY_UMOUNT
static LIST_HEAD(LH_TRY_UMOUNT_PATH);
static DEFINE_MUTEX(susfs_try_umount_lock);

struct susfs_try_umount_pending {
	struct list_head list;
	char target_pathname[SUSFS_MAX_LEN_PATHNAME];
	int mnt_mode;
};

int susfs_add_try_umount(void __user **arg) {
	struct st_susfs_try_umount_list *cursor = NULL;
	struct st_susfs_try_umount_list *new_list = NULL;
	struct st_susfs_try_umount info;
	void __user *user_info = *arg;

	if (copy_from_user(&info, user_info, sizeof(info))) {
		SUSFS_LOGE("failed copying from userspace\n");
		return 1;
	}

	new_list = kmalloc(sizeof(struct st_susfs_try_umount_list), GFP_KERNEL);
	if (!new_list) {
		SUSFS_LOGE("SUSFS[try_umount] no enough memory\n");
		return -ENOMEM;
	}

	memcpy(&new_list->info, &info, sizeof(info));
	INIT_LIST_HEAD(&new_list->list);

	mutex_lock(&susfs_try_umount_lock);
	list_for_each_entry(cursor, &LH_TRY_UMOUNT_PATH, list) {
		if (unlikely(!strcmp(info.target_pathname, cursor->info.target_pathname))) {
			mutex_unlock(&susfs_try_umount_lock);
			kfree(new_list);
			SUSFS_LOGE("SUSFS[try_umount] target_pathname: '%s' already exists\n",
				info.target_pathname);
			return -EEXIST;
		}
	}
	list_add_tail(&new_list->list, &LH_TRY_UMOUNT_PATH);
	mutex_unlock(&susfs_try_umount_lock);
	SUSFS_LOGI("SUSFS[try_umount] target_pathname: '%s', mnt_mode: %d, added\n",
		new_list->info.target_pathname, new_list->info.mnt_mode);
	return 0;
}

void susfs_try_umount(uid_t target_uid) {
	struct st_susfs_try_umount_list *cursor;
	struct susfs_try_umount_pending *pending;
	struct susfs_try_umount_pending *pending_cursor, *pending_tmp;
	LIST_HEAD(pending_list);

	/* Snapshot under the list lock, then perform path lookup and unmounting
	 * without holding it.  The reverse insertion order is preserved. */
	mutex_lock(&susfs_try_umount_lock);
	list_for_each_entry_reverse(cursor, &LH_TRY_UMOUNT_PATH, list) {
		pending = kmalloc(sizeof(*pending), GFP_KERNEL);
		if (!pending) {
			SUSFS_LOGE("SUSFS[try_umount] snapshot allocation failed\n");
			break;
		}
		strlcpy(pending->target_pathname, cursor->info.target_pathname,
				sizeof(pending->target_pathname));
		pending->mnt_mode = cursor->info.mnt_mode;
		INIT_LIST_HEAD(&pending->list);
		list_add_tail(&pending->list, &pending_list);
	}
	mutex_unlock(&susfs_try_umount_lock);

	list_for_each_entry_safe(pending_cursor, pending_tmp, &pending_list, list) {
		int ret;

		if (pending_cursor->mnt_mode == TRY_UMOUNT_DEFAULT)
			ret = ksu_try_umount(pending_cursor->target_pathname, false, 0);
		else if (pending_cursor->mnt_mode == TRY_UMOUNT_DETACH)
			ret = ksu_try_umount(pending_cursor->target_pathname, false,
					MNT_DETACH);
		else {
			SUSFS_LOGE("SUSFS[try_umount] path '%s' uid=%u unsupported mode=%d\n",
				pending_cursor->target_pathname, target_uid,
				pending_cursor->mnt_mode);
			list_del(&pending_cursor->list);
			kfree(pending_cursor);
			continue;
		}
		SUSFS_LOGI("SUSFS[try_umount] path '%s' uid=%u mode=%d ret=%d\n",
			pending_cursor->target_pathname, target_uid,
			pending_cursor->mnt_mode, ret);
		list_del(&pending_cursor->list);
		kfree(pending_cursor);
	}
}

#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT
void susfs_auto_add_try_umount_for_bind_mount(struct path *path) {
	struct st_susfs_try_umount_list *cursor = NULL;
	struct st_susfs_try_umount_list *new_list = NULL;
	char *pathname = NULL, *dpath = NULL;
#ifdef CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT
	bool is_magic_mount_path = false;
#endif

	if (susfs_auto_marker_present(DATA_ADB_NO_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT,
			&susfs_auto_try_marker_logged, "try_umount"))
		return;

#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
	if (path->dentry->d_inode &&
		path->dentry->d_inode->i_state & INODE_STATE_SUS_KSTAT) {
		SUSFS_LOGI("skip adding path to try_umount list as its inode is flagged INODE_STATE_SUS_KSTAT already\n");
		return;
	}
#endif

	pathname = kmalloc(PAGE_SIZE, GFP_KERNEL);
	if (!pathname) {
		SUSFS_LOGE("no enough memory\n");
		return;
	}

	dpath = d_path(path, pathname, PAGE_SIZE);
	if (IS_ERR(dpath)) {
		SUSFS_LOGE("SUSFS[try_umount] d_path failed: %ld\n", PTR_ERR(dpath));
		goto out_free_pathname;
	}

#ifdef CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT
	if (strstr(dpath, MAGIC_MOUNT_WORKDIR)) {
		is_magic_mount_path = true;
	}
#endif

	new_list = kmalloc(sizeof(struct st_susfs_try_umount_list), GFP_KERNEL);
	if (!new_list) {
		SUSFS_LOGE("SUSFS[try_umount] no enough memory\n");
		goto out_free_pathname;
	}

	#ifdef CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT
	if (is_magic_mount_path)
		strlcpy(new_list->info.target_pathname,
			dpath + strlen(MAGIC_MOUNT_WORKDIR),
			sizeof(new_list->info.target_pathname));
	else
	#endif
		strlcpy(new_list->info.target_pathname, dpath,
			sizeof(new_list->info.target_pathname));
	new_list->info.mnt_mode = TRY_UMOUNT_DETACH;
	INIT_LIST_HEAD(&new_list->list);

	mutex_lock(&susfs_try_umount_lock);
	list_for_each_entry(cursor, &LH_TRY_UMOUNT_PATH, list) {
#ifdef CONFIG_KSU_SUSFS_HAS_MAGIC_MOUNT
		if (is_magic_mount_path && strstr(dpath, cursor->info.target_pathname))
			goto out_duplicate;
#endif
		if (unlikely(!strcmp(dpath, cursor->info.target_pathname))) {
			goto out_duplicate;
		}
	}
	list_add_tail(&new_list->list, &LH_TRY_UMOUNT_PATH);
	mutex_unlock(&susfs_try_umount_lock);
	SUSFS_LOGI("SUSFS[auto_bind] SUSFS[try_umount] target_pathname: '%s', mnt_mode: %d, added\n",
					new_list->info.target_pathname, new_list->info.mnt_mode);
	kfree(pathname);
	return;

out_duplicate:
	mutex_unlock(&susfs_try_umount_lock);
	SUSFS_LOGE("SUSFS[try_umount] target_pathname: '%s' already exists\n", dpath);
	kfree(new_list);
out_free_pathname:
	kfree(pathname);
}
#endif // #ifdef CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT
#endif // #ifdef CONFIG_KSU_SUSFS_TRY_UMOUNT

/* spoof_uname */
#ifdef CONFIG_KSU_SUSFS_SPOOF_UNAME
static spinlock_t susfs_uname_spin_lock;
static struct st_susfs_uname my_uname;
static void susfs_my_uname_init(void) {
	memset(&my_uname, 0, sizeof(my_uname));
}

int susfs_set_uname(void __user **arg) {
	struct st_susfs_uname info;
	void __user *user_info = *arg;
	int err = 0;

	if (copy_from_user(&info, user_info, sizeof(struct st_susfs_uname))) {
		SUSFS_LOGE("SUSFS[uname] failed copying from userspace\n");
		return -EFAULT;
	}

	spin_lock(&susfs_uname_spin_lock);
	if (!strcmp(info.release, "default")) {
		strncpy(my_uname.release, utsname()->release, __NEW_UTS_LEN);
	} else {
		strncpy(my_uname.release, info.release, __NEW_UTS_LEN);
	}
	if (!strcmp(info.version, "default")) {
		strncpy(my_uname.version, utsname()->version, __NEW_UTS_LEN);
	} else {
		strncpy(my_uname.version, info.version, __NEW_UTS_LEN);
	}
	spin_unlock(&susfs_uname_spin_lock);
	SUSFS_LOGI("SUSFS[uname] setting spoofed release: '%s', version: '%s'\n",
				my_uname.release, my_uname.version);

	if (copy_to_user(&((struct st_susfs_uname __user *)user_info)->err,
			 &err, sizeof(err)))
		return -EFAULT;
	return err;
}

void susfs_spoof_uname(struct new_utsname* tmp) {
	unsigned long flags;

	spin_lock_irqsave(&susfs_uname_spin_lock, flags);
	if (unlikely(my_uname.release[0] == '\0')) {
		spin_unlock_irqrestore(&susfs_uname_spin_lock, flags);
		return;
	}
	strncpy(tmp->release, my_uname.release, __NEW_UTS_LEN);
	strncpy(tmp->version, my_uname.version, __NEW_UTS_LEN);
	spin_unlock_irqrestore(&susfs_uname_spin_lock, flags);
}
#endif // #ifdef CONFIG_KSU_SUSFS_SPOOF_UNAME

/* set_log */
#ifdef CONFIG_KSU_SUSFS_ENABLE_LOG
void susfs_set_log(bool enabled) {
	spin_lock(&susfs_spin_lock);
	susfs_is_log_enabled = enabled;
	spin_unlock(&susfs_spin_lock);
	if (susfs_is_log_enabled) {
		pr_info("susfs: enable logging to kernel");
	} else {
		pr_info("susfs: disable logging to kernel");
	}
}
#endif // #ifdef CONFIG_KSU_SUSFS_ENABLE_LOG

/* spoof_cmdline_or_bootconfig */
#ifdef CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG
static char *fake_cmdline_or_bootconfig = NULL;
static DEFINE_MUTEX(susfs_cmdline_mutex);
int susfs_set_cmdline_or_bootconfig(void __user **arg) {
	struct st_susfs_spoof_cmdline_or_bootconfig *info;
	void __user *user_info = *arg;
	char *new_cmdline;
	int ret;

	info = kzalloc(sizeof(*info), GFP_KERNEL);
	if (!info) {
		SUSFS_LOGE("SUSFS[cmdline] unable to allocate ABI buffer\n");
		return -ENOMEM;
	}

	if (copy_from_user(info, user_info, sizeof(*info))) {
		SUSFS_LOGE("SUSFS[cmdline] failed copying from userspace\n");
		kfree(info);
		return -EFAULT;
	}

	new_cmdline = kmemdup(info->fake_cmdline_or_bootconfig,
				      sizeof(info->fake_cmdline_or_bootconfig), GFP_KERNEL);
	if (!new_cmdline) {
		SUSFS_LOGE("SUSFS[cmdline] unable to allocate fake cmdline buffer\n");
		kfree(info);
		return -ENOMEM;
	}
	new_cmdline[SUSFS_FAKE_CMDLINE_OR_BOOTCONFIG_SIZE - 1] = '\0';

	mutex_lock(&susfs_cmdline_mutex);
	kfree(fake_cmdline_or_bootconfig);
	fake_cmdline_or_bootconfig = new_cmdline;
	mutex_unlock(&susfs_cmdline_mutex);

	SUSFS_LOGI("SUSFS[cmdline] fake cmdline buffer installed, length=%zu\n",
			strnlen(new_cmdline, SUSFS_FAKE_CMDLINE_OR_BOOTCONFIG_SIZE));
	info->err = 0;
	ret = copy_to_user(user_info, info, sizeof(*info)) ? -EFAULT : 0;
	if (ret)
		SUSFS_LOGE("SUSFS[cmdline] failed copying result to userspace\n");
	kfree(info);
	return ret;
}

int susfs_spoof_cmdline_or_bootconfig(struct seq_file *m) {
	size_t len;

	mutex_lock(&susfs_cmdline_mutex);
	if (fake_cmdline_or_bootconfig == NULL) {
		mutex_unlock(&susfs_cmdline_mutex);
		return 1;
	}

	len = strnlen(fake_cmdline_or_bootconfig,
			SUSFS_FAKE_CMDLINE_OR_BOOTCONFIG_SIZE);
	while (len > 0 && (fake_cmdline_or_bootconfig[len - 1] == '\n' ||
				   fake_cmdline_or_bootconfig[len - 1] == '\r'))
		len--;
	seq_write(m, fake_cmdline_or_bootconfig, len);
	seq_putc(m, '\n');
	mutex_unlock(&susfs_cmdline_mutex);
	return 0;
}
#endif

/* open_redirect */
#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT
static DEFINE_HASHTABLE(OPEN_REDIRECT_HLIST, 10);
static int susfs_update_open_redirect_inode(struct st_susfs_open_redirect_hlist *new_entry) {
	struct path path_target;
	struct inode *inode_target;
	int err = 0;

	err = kern_path(new_entry->target_pathname, LOOKUP_FOLLOW, &path_target);
	if (err) {
		SUSFS_LOGE("Failed opening file '%s'\n", new_entry->target_pathname);
		return err;
	}

	inode_target = d_inode(path_target.dentry);
	if (!inode_target) {
		SUSFS_LOGE("inode_target is NULL\n");
		err = 1;
		goto out_path_put_target;
	}

	spin_lock(&inode_target->i_lock);
	inode_target->i_state |= INODE_STATE_OPEN_REDIRECT;
	spin_unlock(&inode_target->i_lock);

out_path_put_target:
	path_put(&path_target);
	return err;
}

int susfs_add_open_redirect(struct st_susfs_open_redirect* __user user_info) {
	struct st_susfs_open_redirect info;
	struct st_susfs_open_redirect_hlist *new_entry, *tmp_entry;
	struct hlist_node *tmp_node;
	int bkt;
	bool update_hlist = false;

	if (copy_from_user(&info, user_info, sizeof(info))) {
		SUSFS_LOGE("failed copying from userspace\n");
		return 1;
	}

	spin_lock(&susfs_spin_lock);
	hash_for_each_safe(OPEN_REDIRECT_HLIST, bkt, tmp_node, tmp_entry, node) {
		if (!strcmp(tmp_entry->target_pathname, info.target_pathname)) {
			hash_del(&tmp_entry->node);
			kfree(tmp_entry);
			update_hlist = true;
			break;
		}
	}
	spin_unlock(&susfs_spin_lock);

	new_entry = kmalloc(sizeof(struct st_susfs_open_redirect_hlist), GFP_KERNEL);
	if (!new_entry) {
		SUSFS_LOGE("no enough memory\n");
		return 1;
	}

	new_entry->target_ino = info.target_ino;
	strncpy(new_entry->target_pathname, info.target_pathname, SUSFS_MAX_LEN_PATHNAME-1);
	strncpy(new_entry->redirected_pathname, info.redirected_pathname, SUSFS_MAX_LEN_PATHNAME-1);
	if (susfs_update_open_redirect_inode(new_entry)) {
		SUSFS_LOGE("failed adding path '%s' to OPEN_REDIRECT_HLIST\n", new_entry->target_pathname);
		kfree(new_entry);
		return 1;
	}

	spin_lock(&susfs_spin_lock);
	hash_add(OPEN_REDIRECT_HLIST, &new_entry->node, info.target_ino);
	if (update_hlist) {
		SUSFS_LOGI("target_ino: '%lu', target_pathname: '%s', redirected_pathname: '%s', is successfully updated to OPEN_REDIRECT_HLIST\n",
				new_entry->target_ino, new_entry->target_pathname, new_entry->redirected_pathname);	
	} else {
		SUSFS_LOGI("target_ino: '%lu', target_pathname: '%s' redirected_pathname: '%s', is successfully added to OPEN_REDIRECT_HLIST\n",
				new_entry->target_ino, new_entry->target_pathname, new_entry->redirected_pathname);
	}
	spin_unlock(&susfs_spin_lock);
	return 0;
}

struct filename* susfs_get_redirected_path(unsigned long ino) {
	struct st_susfs_open_redirect_hlist *entry;

	hash_for_each_possible(OPEN_REDIRECT_HLIST, entry, node, ino) {
		if (entry->target_ino == ino) {
			SUSFS_LOGI("Redirect for ino: %lu\n", ino);
			return getname_kernel(entry->redirected_pathname);
		}
	}
	return ERR_PTR(-ENOENT);
}
#endif // #ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT

/* sus_su */
#ifdef CONFIG_KSU_SUSFS_SUS_SU
bool susfs_is_sus_su_hooks_enabled __read_mostly = false;
static int susfs_sus_su_working_mode = 0;
extern void ksu_susfs_enable_sus_su(void);
extern void ksu_susfs_disable_sus_su(void);

int susfs_get_sus_su_working_mode(void) {
	return susfs_sus_su_working_mode;
}

int susfs_sus_su(struct st_sus_su* __user user_info) {
	struct st_sus_su info;
	int last_working_mode = susfs_sus_su_working_mode;

	if (copy_from_user(&info, user_info, sizeof(struct st_sus_su))) {
		SUSFS_LOGE("failed copying from userspace\n");
		return 1;
	}

	if (info.mode == SUS_SU_WITH_HOOKS) {
		if (last_working_mode == SUS_SU_WITH_HOOKS) {
			SUSFS_LOGE("current sus_su mode is already %d\n", SUS_SU_WITH_HOOKS);
			return 1;
		}
		if (last_working_mode != SUS_SU_DISABLED) {
			SUSFS_LOGE("please make sure the current sus_su mode is %d first\n", SUS_SU_DISABLED);
			return 2;
		}
		ksu_susfs_enable_sus_su();
		susfs_sus_su_working_mode = SUS_SU_WITH_HOOKS;
		susfs_is_sus_su_hooks_enabled = true;
		SUSFS_LOGI("core kprobe hooks for ksu are disabled!\n");
		SUSFS_LOGI("non-kprobe hook sus_su is enabled!\n");
		SUSFS_LOGI("sus_su mode: %d\n", SUS_SU_WITH_HOOKS);
		return 0;
	} else if (info.mode == SUS_SU_DISABLED) {
		if (last_working_mode == SUS_SU_DISABLED) {
			SUSFS_LOGE("current sus_su mode is already %d\n", SUS_SU_DISABLED);
			return 1;
		}
		susfs_is_sus_su_hooks_enabled = false;
		ksu_susfs_disable_sus_su();
		susfs_sus_su_working_mode = SUS_SU_DISABLED;
		if (last_working_mode == SUS_SU_WITH_HOOKS) {
			SUSFS_LOGI("core kprobe hooks for ksu are enabled!\n");
			goto out;
		}
out:
		if (copy_to_user(user_info, &info, sizeof(info)))
			SUSFS_LOGE("copy_to_user() failed\n");
		return 0;
	} else if (info.mode == SUS_SU_WITH_OVERLAY) {
		SUSFS_LOGE("sus_su mode %d is deprecated\n", SUS_SU_WITH_OVERLAY);
		return 1;
	}
	return 1;
}
#endif // #ifdef CONFIG_KSU_SUSFS_SUS_SU

/* susfs_init */
void susfs_init(void) {
	spin_lock_init(&susfs_spin_lock);
#ifdef CONFIG_KSU_SUSFS
	INIT_WORK(&susfs_extra_works, susfs_extra_workfn);
#endif
#ifdef CONFIG_KSU_SUSFS_SPOOF_UNAME
	spin_lock_init(&susfs_uname_spin_lock);
	susfs_my_uname_init();
#endif
	SUSFS_LOGI("SUSFS[init] susfs is initialized! version: " SUSFS_VERSION "\n");
}

/*
 * ReSukiSU's current SUSFS ABI keeps process state in task_struct.  These
 * helpers are deliberately small and only expose state used by the 4.14
 * inline-hook path; they do not pretend that unsupported SUSFS features are
 * available.
 */
#ifdef CONFIG_KSU_SUSFS
static bool susfs_hide_sus_mnts_for_non_su_procs __read_mostly;
static atomic_t susfs_sdcard_monitor_started = ATOMIC_INIT(0);
static atomic_t susfs_extra_work_seen = ATOMIC_INIT(0);

struct susfs_bool_cmd {
	bool enabled;
	int err;
};

struct susfs_show_version_cmd {
	char susfs_version[SUSFS_MAX_VERSION_BUFSIZE];
	int err;
};

struct susfs_show_variant_cmd {
	char susfs_variant[SUSFS_MAX_VARIANT_BUFSIZE];
	int err;
};

struct susfs_show_features_cmd {
	char enabled_features[SUSFS_ENABLED_FEATURES_SIZE];
	int err;
};

static void susfs_extra_workfn(struct work_struct *work)
{
	atomic_set(&susfs_extra_work_seen, 1);
#ifdef CONFIG_KSU_SUSFS_SUS_PATH
	susfs_run_sus_path_loop();
#endif
	SUSFS_LOGI("deferred SUSFS process update observed\n");
}

struct work_struct susfs_extra_works;

static void susfs_sdcard_monitor_workfn(struct work_struct *work)
{
	struct path path;

	if (!kern_path("/data/media", LOOKUP_FOLLOW, &path)) {
		SUSFS_LOGI("sdcard monitor: /data/media is available\n");
		path_put(&path);
	} else {
		SUSFS_LOGI("sdcard monitor: /data/media is not available yet\n");
	}
}

static DECLARE_WORK(susfs_sdcard_monitor_work, susfs_sdcard_monitor_workfn);

bool susfs_is_current_proc_no_su(void)
{
	return current->susfs_task_state & TASK_STRUCT_NON_ROOT_USER_APP_PROC;
}

void susfs_set_current_proc_no_su(void)
{
	current->susfs_task_state |= TASK_STRUCT_NON_ROOT_USER_APP_PROC;
}

void susfs_clear_current_proc_no_su(void)
{
	current->susfs_task_state &= ~TASK_STRUCT_NON_ROOT_USER_APP_PROC;
}

bool susfs_is_current_proc_umounted(void)
{
	return current->susfs_task_state & TASK_STRUCT_UMOUNTED;
}

#ifdef CONFIG_KSU_SUSFS_SUS_PATH
bool susfs_is_current_proc_umounted_app(void)
{
	return susfs_is_current_proc_umounted() && current_uid().val >= 10000;
}
#endif

void susfs_set_current_proc_umounted(void)
{
	current->susfs_task_state |= TASK_STRUCT_UMOUNTED;
}

void susfs_set_current_proc_umounted_for_zygote_next(void)
{
	current->susfs_task_state |= TASK_STRUCT_ZYGOTE_NEXT;
}

bool susfs_is_hide_sus_mnts_for_non_su_procs(void)
{
	return susfs_hide_sus_mnts_for_non_su_procs;
}

void susfs_start_sdcard_monitor_fn(void)
{
	if (atomic_cmpxchg(&susfs_sdcard_monitor_started, 0, 1) == 0)
		schedule_work(&susfs_sdcard_monitor_work);
}

static int susfs_copy_bool_result(void __user *user_info, bool enabled, int err)
{
	struct susfs_bool_cmd result = { .enabled = enabled, .err = err };

	if (copy_to_user(user_info, &result, sizeof(result)))
		return -EFAULT;
	return err;
}

void susfs_set_hide_sus_mnts_for_non_su_procs(void __user **arg)
{
	struct susfs_bool_cmd info;
	void __user *user_info = *arg;

	if (copy_from_user(&info, user_info, sizeof(info)))
		return;
	susfs_hide_sus_mnts_for_non_su_procs = info.enabled;
	SUSFS_LOGI("hide suspicious mounts for non-su processes: %d\n", info.enabled);
	susfs_copy_bool_result(user_info, info.enabled, 0);
}

int susfs_enable_log(void __user **arg)
{
	struct susfs_bool_cmd info;
	void __user *user_info = *arg;

	if (copy_from_user(&info, user_info, sizeof(info)))
		return -EFAULT;
	/* The log command itself must be able to turn logging back on. */
	susfs_set_log(info.enabled);
	return susfs_copy_bool_result(user_info, info.enabled, 0);
}

int susfs_set_avc_log_spoofing(void __user **arg)
{
	void __user *user_info = *arg;

	return susfs_copy_bool_result(user_info, false,
			SUSFS_ERR_CMD_NOT_SUPPORTED);
}

int susfs_get_enabled_features(void __user **arg)
{
	struct susfs_show_features_cmd *info;
	void __user *user_info = *arg;
	int len = 0;

	info = kzalloc(sizeof(*info), GFP_KERNEL);
	if (!info)
		return -ENOMEM;

	#ifdef CONFIG_KSU_SUSFS_SUS_PATH
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len, "SUS_PATH\n");
	#endif
	#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len, "SUS_MOUNT\n");
	#endif
#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len, "SUS_KSTAT\n");
#endif
#ifdef CONFIG_KSU_SUSFS_SPOOF_UNAME
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len, "SPOOF_UNAME\n");
#endif
#ifdef CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len,
			 "HIDE_KSU_SUSFS_SYMBOLS\n");
#endif
#ifdef CONFIG_KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len,
			 "SPOOF_CMDLINE_OR_BOOTCONFIG\n");
#endif
#ifdef CONFIG_KSU_SUSFS_TRY_UMOUNT
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len, "TRY_UMOUNT\n");
#endif
#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_SUS_KSU_DEFAULT_MOUNT
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len,
			 "AUTO_ADD_SUS_KSU_DEFAULT_MOUNT\n");
#endif
#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_SUS_BIND_MOUNT
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len,
			 "AUTO_ADD_SUS_BIND_MOUNT\n");
#endif
#ifdef CONFIG_KSU_SUSFS_AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len,
			 "AUTO_ADD_TRY_UMOUNT_FOR_BIND_MOUNT\n");
#endif
#ifdef CONFIG_KSU_SUSFS_ENABLE_LOG
	len += scnprintf(info->enabled_features + len,
			 sizeof(info->enabled_features) - len, "ENABLE_LOG\n");
#endif
	info->err = 0;
	if (copy_to_user(user_info, info, sizeof(*info))) {
		kfree(info);
		return -EFAULT;
	}
	kfree(info);
	return 0;
}

int susfs_show_version(void __user **arg)
{
	struct susfs_show_version_cmd info;
	void __user *user_info = *arg;

	memset(&info, 0, sizeof(info));
	strncpy(info.susfs_version, SUSFS_VERSION,
			 sizeof(info.susfs_version) - 1);
	info.err = 0;
	if (copy_to_user(user_info, &info, sizeof(info)))
		return -EFAULT;
	return 0;
}

int susfs_show_variant(void __user **arg)
{
	struct susfs_show_variant_cmd info;
	void __user *user_info = *arg;

	memset(&info, 0, sizeof(info));
	strncpy(info.susfs_variant, SUSFS_VARIANT,
			 sizeof(info.susfs_variant) - 1);
	info.err = 0;
	if (copy_to_user(user_info, &info, sizeof(info)))
		return -EFAULT;
	return 0;
}
#endif

/* No module exit is needed becuase it should never be a loadable kernel module */
//void __init susfs_exit(void)
