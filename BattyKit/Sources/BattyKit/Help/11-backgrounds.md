# Backgrounds and See-Through

A terminal can show a picture behind its text, let the desktop and other windows show through, or both. Turn the image and the terminal down together to tint a picture and still see what is behind it. Both are off until you set them.

## Where to set a background

There are four levels, and the most specific one wins.

1. **Tab:** right-click a Tab's chip and choose **Background…**. **Clear Background** removes it, and the Tab follows its Pane again.
2. **Pane:** the gear on a Pane's row in the sidebar, beside the eye. Expand a session's Pane list to see it. The gear is filled in while the Pane has its own background. Only terminal Panes have one.
3. **Session:** right-click a session and choose **Set Session Background…**. **Clear Session Background** removes it.
4. **Everywhere else:** the **Background** section of **Settings → Appearance** (`Cmd-,`). **Restore Defaults** turns it off.

A Pane or Session with no background of its own shows **Follow App Default** selected (**Follow Session** for a Pane whose session has its own background). Choose **Custom for This Pane** or **Custom for This Session** to set values. Changes apply as you make them, so the terminal is your preview. **Cancel** puts back what was there, and **Done** keeps it.

A Tab's background wins over its Pane's, Session's and Settings'. Changing a Pane's background from its gear replaces the Tabs' own backgrounds in that Pane, so the last change wins; **Cancel** in the Pane's sheet puts them back. **Set Session Background…** leaves Pane and Tab backgrounds alone. New Tabs and **Duplicate Tab** follow the Pane.

A custom background is complete, so it ignores later changes to the levels above it. A Pane's background covers all its Tabs, including new ones, and a new split starts out following instead of copying it. A Session's background reaches every terminal Pane in the session, including later ones, except a Pane with its own.

Tab, Pane and Session backgrounds aren't saved. They end when you quit Batty, and **Duplicate Session** doesn't copy them. The Settings background is saved. To keep one with a session, save the session as a [Project](10-projects.md).

## The controls

- **Image:** **Choose…** opens your images, and **Add from File…** there brings in a PNG or JPEG. **None** removes it, also when the row says that the image is "not on this Mac". Animation isn't supported. Batty keeps its own copy, scaled down if its longest side is over 4096 pixels, so moving your file changes nothing. The first image you choose starts at 15% **Image Opacity**, as a tint.
- **Image Size:** **Fit** shows the whole image and can leave empty space. **Fill**, the default, covers the Pane, keeps the image's proportions and crops what overflows. **Stretch** covers the Pane and distorts the image to its shape. **Actual Size** draws the image unscaled.
- **Position:** where the image sits.
- **Image Opacity:** relative to **Terminal Opacity**.
- **Terminal Opacity:** below 100%, the desktop and other windows show through.
- **Include programs that paint their own background:** programs such as vim or htop that paint their own colors stay opaque unless you turn this on. It is available below 100%.

## One picture behind all Panes

The image of a Session, and so of a Project, is one picture behind all of that session's Panes. Splitting, closing or resizing Panes doesn't move or scale it; resizing the window does. **Image Size** and **Position** apply to the whole area that holds the Panes. The sidebar, title bar and tab bars stay solid.

Git Status, Process Status, System Metrics, LM Studio Dashboard and Logs let the picture through too. They always keep at least 80% of their own color over it, so most text stays readable at any **Image Opacity**, and their header row stays solid. With **Reduce Transparency** on in the Mac's Accessibility settings, they are solid.

A Tab or Pane with its own background keeps it, drawn in its own Pane. If its **Terminal Opacity** is below 100%, the session's picture shows through it. The image from **Settings** is still drawn separately in each Pane, and each Tab keeps its own copy in memory. To get one picture behind all Panes, set it on the session or on a [Project](10-projects.md).

While a session has a picture and **Image Opacity** is above 50%, programs that paint their own background stay opaque, also with **Include programs that paint their own background** on.

## Background Images

**Pane → Background Images…**, or **Choose…** in any background control, opens your images, with each one's thumbnail, what uses it and its size. Picking one from the Pane menu sets it on the focused Pane. **Add from File…** brings in a new one. Images stay until you remove them.

To remove an image, right-click it and choose **Remove…**, or select it with the arrow keys and click **Remove…** or press Delete. A click picks the image instead. Batty lists what uses the image and asks first. Those uses then have no image, and keep their other settings: terminals lose the picture right away, Settings shows **None**, and a Project opens with no picture. A Shared Project changes on this Mac only. If Batty can't read all your saved Projects, it removes nothing and says why.

If Batty's copy of the image in Settings goes missing or changes, terminals open with no picture and Settings asks you to choose it again.

## Background Sets

**Background Sets**, at the top of every Background Images picker, shows sets of pictures from the Batty website, using thumbnails only.

- Nothing is fetched from the Batty website until you first open **Background Sets**.
- Choosing a picture as a background downloads it once. The sheet stays open while it downloads, and your old background stays until it finishes. Click the picture again to stop the download, or click another to download that one instead. After that the picture works offline.
- Pictures from Background Sets stay in their sets and don't appear under **My Images**.
- Offline, Background Sets shows the last copy it saw.
- A picture the website drops keeps working wherever you use it.

### Adding your own catalog

A Background Catalog is a JSON file listing Background Sets. Besides the built-in catalog, you can add your own in **Settings → Appearance → Background Catalogs**: type its `https://` address and click **Add**. Batty fetches it once to check it, then lists its sets in **Background Sets** after the built-in ones. Only `https://` addresses can be added, up to 20.

Batty checks each catalog you add at launch and once a day, unless you turn off **Check background catalogs automatically**. It checks the built-in catalog the same way, but only after you first open **Background Sets**. Opening **Background Sets** also checks them. **Check Now** checks one right away; on the built-in catalog it is available once you have opened **Background Sets**. Each row shows its last check or its error. **Remove** takes the catalog out of the list; a picture from it that you already use as a background keeps working.

Each image in a catalog can have an optional `description`, up to 300 characters of plain text. It is only for AI agents: when you ask one for "something calm and dark", it can choose by what the pictures show (from 1.6.7). Batty never shows it, and the filter field doesn't search it. A good description says what the picture shows and where, its main colors, whether it is dark or light and calm or busy, and where text reads well over it. The images in the built-in catalog all have one.

Agents read descriptions with `batty background list --json` or the MCP tool `background_list`.

## See-through windows

While any terminal Pane in any session of a window is below 100% **Terminal Opacity**, that window lets the desktop and other apps show through those terminals.

- A Pane at 100% stays solid, and so do the other views in a session without a picture, the sidebar, title bar, tab bars and, unless the session has a picture, the dividers.
- Native full screen is always opaque.
- Each window decides for itself.
- There is no blur, so what is behind the window stays sharp.

In Batty Beta, the only background image copied to iCloud Drive is the one on a Shared [Project](10-projects.md). Images in the library, on a Pane or Session, in Settings or on a local Project stay on this Mac.
